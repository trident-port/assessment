#!/usr/bin/env bash
# ============================================================================
# tp-pre.sh — Trident Port pre-engagement inventory.
#
# WHAT IT IS FOR
#
# An inventory of the storage of one cluster, to plan a move of its volumes to
# NetApp Trident:
#
#   * every namespace, every claim, what holds it, and how it would be stopped
#   * the totals the destination has to be sized against
#   * a CSV, so waves can be planned in a spreadsheet
#
# Changes nothing in the estate. Every command is `get`, `version`, `auth can-i`
# or a REST GET against ONTAP, with exceptions that are each named where they
# run and that are OFF unless asked for:
#   --all-nodes     above 100 nodes a sample by node model is looked at, and
#                   volume statistics are asked of 100 nodes at most. This
#                   asks every node.
#   --probe-pull    a throwaway pod `tp-pull-probe` (created, then deleted by name)
#   --count-files   a bounded read-only `find` through `kubectl exec`
# and one that is on: `kubectl exec` into pods that are already running to READ
# (tridentctl get on the Trident controller; kernel-module state through the
# Trident node plugin). Nothing is patched or scaled. The file can be handed to
# their reviewer before it is run.
#
# ONE MORE, ALSO OFF UNLESS ASKED FOR, AND THIS ONE CREATES THINGS:
#   --bench         measure how fast a copy runs here and add the migration-time
#                   tables to the summary. It runs the sibling script tp-bench.sh
#                   (a temporary namespace `tp-bench` with small volumes, all of
#                   it deleted when it ends) and then tp-estimate. Both files
#                   must sit beside this one. Read BENCH.md first.
#
# SECTION G2 writes the machine-readable half: tp-pre-<context>-<date>.json (every
# claim, workload, Argo/Flux object, operator, node, ...) and .md (the risks, on
# top, in words), and bundles all four files into one .tgz to send back. A
# section the account cannot read says `unknown: forbidden (<verb> <resource>)`.
#
# WHAT LEAVES THE CLUSTER
#
# A shape, never data. Secrets are not read, and
# values of env, command and args are searched for claim names and never written
# to the report; while the run lasts they sit in its temporary files, removed at
# the end and on Ctrl-C.
# A dump for a machine is a separate job. This one prints tables a person reads.
#
# TWO SECTIONS, BECAUSE ACCESS DIFFERS
#
#   Kubernetes    always. Needs only kubectl (or oc).
#   The array     only if ONTAP credentials are to hand. Skipped cleanly
#                 otherwise, with the exact commands to hand to whoever does
#                 have them.
#
# USAGE
#   bash tp-pre.sh                        every namespace holding a claim
#   bash tp-pre.sh -n prod-a,prod-b       only these
#   bash tp-pre.sh --count-files          also count files per claim (find, bounded by
#                                      TP_COUNT_TIMEOUT s / TP_COUNT_CAP files per
#                                      claim and TP_COUNT_MAX_PVCS claims; execs a
#                                      read-only find in the pod that mounts it)
#   bash tp-pre.sh --probe-pull           also run a pod to test the image pull (CREATES a
#                                      pod, then deletes it) - off by default
#   bash tp-pre.sh --probe-pull --probe-image <registry>/<image>:<tag>
#                                      the same test with an image your registry serves
#                                      (or set TP_PROBE_IMAGE), default alpine:3.19
#   bash tp-pre.sh --bench --dest-sc <class>
#                                      also MEASURE copy speed and estimate the time of
#                                      the migration. CREATES a namespace tp-bench and
#                                      small volumes in the source classes and in
#                                      <class>, and deletes them at the end. Needs
#                                      tp-bench.sh and tp-estimate beside this file.
#                                      --source-sc a,b limits the source classes (default:
#                                      every class that holds a claim);
#                                      --bench-size small|medium|large|<GiB> sets how much
#                                      test data is written (default medium, about 60 GiB
#                                      per source class). It states the space and the time
#                                      first and asks; --yes skips the question;
#                                      --bench-image IMG names the image with rsync;
#                                      --bench-args "..." passes more options on
#                                      (see bash tp-bench.sh --help)
#   bash tp-pre.sh --read-timeout 600     seconds allowed to each batch read (default 300)
#   bash tp-pre.sh --node-debug           oc only: when the node plugin has no shell,
#                                      read the node with a temporary `oc debug node`
#                                      pod (oc deletes it on exit)
#   ONTAP_MGMT_LIF=1.2.3.4 ONTAP_USER=admin bash tp-pre.sh
#                                      asks for the password without echoing it; if
#                                      ONTAP_PASS is already set it is used as is
#
# LEAVES ON THEIR DISK, in the directory it is run from
#   tp-pre-<context>-<date>.txt           the report, as printed
#   tp-pre-<context>-<date>.csv           one row per claim, for planning
#   tp-pre-<context>-<date>.json          the inventory
#   tp-pre-<context>-<date>.md            its summary, with the risks
#   tp-pre-<context>-<date>-requests.log  every command sent to the cluster
#   tp-pre-<context>-<date>.tgz           the files above, in one
#   With --bench also tp-bench-* and tp-estimate-*.
# ============================================================================
set -uo pipefail

tp_usage() {
cat <<'TP_USAGE'
USAGE
  bash tp-pre.sh                        every namespace holding a claim
  bash tp-pre.sh -n prod-a,prod-b       only these
  bash tp-pre.sh --count-files          also count files per claim (find, bounded by
                                     TP_COUNT_TIMEOUT s / TP_COUNT_CAP files per
                                     claim and TP_COUNT_MAX_PVCS claims; execs a
                                     read-only find in the pod that mounts it)
  bash tp-pre.sh --probe-pull           also run a pod to test the image pull (CREATES a
                                     pod, then deletes it) - off by default
  bash tp-pre.sh --probe-pull --probe-image <registry>/<image>:<tag>
                                     the same test with an image your registry serves
                                     (or set TP_PROBE_IMAGE), default alpine:3.19
  bash tp-pre.sh --bench --dest-sc <class>
                                     also MEASURE copy speed and estimate the time of
                                     the migration. CREATES a namespace tp-bench and
                                     small volumes in the source classes and in
                                     <class>, and deletes them at the end. Needs
                                     tp-bench.sh and tp-estimate beside this file.
                                     --source-sc a,b limits the source classes (default:
                                     every class that holds a claim);
                                     --bench-size small|medium|large|<GiB> sets how much
                                     test data is written (default medium, about 60 GiB
                                     per source class). It states the space and the time
                                     first and asks; --yes skips the question;
                                     --bench-image IMG names the image with rsync;
                                     --bench-args "..." passes more options on
                                     (see bash tp-bench.sh --help)
  bash tp-pre.sh --print-clusterrole    print the read-only ClusterRole for this cluster, with the
                                     types of its operators, and exit
  bash tp-pre.sh --read-timeout 600     seconds allowed to each batch read (default 300)
  bash tp-pre.sh --node-debug           oc only: when the node plugin has no shell,
                                     read the node with a temporary debug pod
                                     (oc deletes it on exit)
  ONTAP_MGMT_LIF=1.2.3.4 ONTAP_USER=admin bash tp-pre.sh
                                     asks for the password without echoing it; if
                                     ONTAP_PASS is already set it is used as is

PERMISSIONS
  Read only (get, list), and get nodes/proxy for the used size of each claim.
  Creating pods/exec is needed by --count-files, and by default to read Trident
  and the kernel modules of the nodes. Without it those say unknown.

FILES
  tp-pre-<context>-<date>.txt .csv .json .md -requests.log .tgz
  When it ends, send them to the person who asked you to run it.
TP_USAGE
}

NS_FILTER=""
TP_PRINT_INTERNAL=true
TP_PRINT_ROLE=false
TP_NODE_DEBUG=false
TP_ALL_NODES=false
TP_COUNT_FILES=false
TP_PROBE_PULL=false
TP_PROBE_IMAGE="${TP_PROBE_IMAGE:-alpine:3.19}"
TP_BENCH=false
TP_BENCH_DEST=""
TP_BENCH_SRC=""
TP_BENCH_IMAGE=""
TP_BENCH_ARGS=""
TP_BENCH_SIZE=""
TP_BENCH_YES=false
TP_READ_TIMEOUT=300
while [ $# -gt 0 ]; do
  case "$1" in
    -n|--namespaces) NS_FILTER="${2:-}"; shift 2 ;;
    --no-internal) TP_PRINT_INTERNAL=false; shift ;;
    --print-clusterrole) TP_PRINT_ROLE=true; shift ;;
    # OpenShift only. Sections H and I read the node plugin by exec; when its
    # container has no shell and no cat, the only way left to read a node is a
    # temporary privileged pod (`oc debug node/<n>`). Off unless asked for.
    --node-debug) TP_NODE_DEBUG=true; shift ;;
    # Above 100 nodes a sample is looked at. This looks at every one.
    --all-nodes) TP_ALL_NODES=true; shift ;;
    --count-files) TP_COUNT_FILES=true; shift ;;
    --probe-pull) TP_PROBE_PULL=true; shift ;;
    --probe-image) TP_PROBE_IMAGE="${2:-}"; shift 2 ;;
    --bench) TP_BENCH=true; shift ;;
    --dest-sc) TP_BENCH_DEST="${2:-}"; shift 2 ;;
    --source-sc) TP_BENCH_SRC="${2:-}"; shift 2 ;;
    --bench-image) TP_BENCH_IMAGE="${2:-}"; shift 2 ;;
    --bench-args) TP_BENCH_ARGS="${2:-}"; shift 2 ;;
    --bench-size) TP_BENCH_SIZE="${2:-}"; shift 2 ;;
    --yes) TP_BENCH_YES=true; shift ;;
    --read-timeout) TP_READ_TIMEOUT="${2:-300}"; shift 2 ;;
    -h|--help) tp_usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

# `oc` is kubectl plus OpenShift's own resources, so prefer it when present.
K=kubectl; command -v oc >/dev/null 2>&1 && K=oc
command -v "$K" >/dev/null 2>&1 || { echo "no kubectl or oc in PATH" >&2; exit 1; }
$K version >/dev/null 2>&1 || $K get --raw=/version >/dev/null 2>&1 || {
  echo "cannot reach the cluster API — check your kubeconfig" >&2; exit 1; }
# ── THE READ-ONLY ROLE ─────────────────────────────────────────────────────
# One place says what this script reads: --print-clusterrole prints it with the
# custom resource types of the cluster, and the package builds its
# clusterrole.yaml from the same text.
TP_ROLE_PY=$(cat <<'TP_ROLE_PY'
import re
import sys

ROLE_NAME = "trident-port-assessment"
CORE_TYPES = ("pods", "persistentvolumeclaims", "persistentvolumes", "namespaces", "nodes", "services",
              "events", "replicationcontrollers", "podtemplates")
# Types named in the script without their group, or whose group has no domain.
SHORT_TYPES = (("snapshot.storage.k8s.io", "volumesnapshots"), ("trident.netapp.io", "tridentorchestrators"),
               ("trident.netapp.io", "tridentnodes"), ("trident.netapp.io", "tridentversions"),
               ("apps", "deployments"), ("apps", "statefulsets"), ("apps", "daemonsets"), ("apps", "replicasets"),
               ("batch", "jobs"), ("batch", "cronjobs"), ("autoscaling", "horizontalpodautoscalers"),
               ("policy", "poddisruptionbudgets"), ("groupsnapshot.storage.k8s.io", "volumegroupsnapshotclasses"),
               ("cdi.kubevirt.io", "datavolumes"), ("kubevirt.io", "virtualmachineinstances"),
               ("apps.openshift.io", "deploymentconfigs"), ("logging.openshift.io", "clusterloggings"))
# Operators the product knows whose entry states no API group.
BARE_TYPES = {"postgresql": ("acid.zalan.do", "postgresqls"), "kafkanodepool": ("kafka.strimzi.io", "kafkanodepools"),
              "mariadb": ("k8s.mariadb.com", "mariadbs"),
              "mongodbcommunity": ("mongodbcommunity.mongodb.com", "mongodbcommunity"),
              "crdbcluster": ("crdb.cockroachlabs.com", "crdbclusters")}
# plural.group, as written where a type is asked for. A label or annotation key
# is followed by "/" and is not one.
NAMED_TYPE = re.compile(r"(?<![\w./-])([a-z][a-z0-9]*s)\.((?:[a-z0-9-]+\.)+(?:io|com|org|sh|net|dev|co))(?![\w/-]|\.\w)")
NOT_A_GROUP = ("k8s.io", "openshift.io", "gcr.io")
# Never granted.
NEVER = ("secrets", "configmaps")


def types_read(text, crds=()):
    """{(group, resource)} the script reads, plus the custom types named in `crds`."""
    found = set(("", name) for name in CORE_TYPES)
    found.update(SHORT_TYPES)
    for name, group in NAMED_TYPE.findall(text):
        # A CSI driver name or a bare vendor domain reads like a type and is not.
        if not group.startswith("csi.") and group not in NOT_A_GROUP:
            found.add((group, name))
    # The name is built here so that this line is not read as the table itself.
    registry = re.search("^TP_REGISTRY" + '_CRDS="([^"]*)"', text, re.M)
    for pair in registry.group(1).split(";") if registry else []:
        resource = pair.partition("=")[2]
        if "." in resource:
            plural, group = resource.split(".", 1)
            found.add((group, plural))
        elif resource in BARE_TYPES:
            found.add(BARE_TYPES[resource])
    for name in crds:
        plural, _dot, group = name.partition(".")
        found.add((group, plural))
    # "k8s.mariadb.com" is the group of a type, not the type "k8s" of "mariadb.com".
    groups = set(group for group, _plural in found)
    return set(x for x in found if x[1] not in NEVER and "%s.%s" % (x[1], x[0]) not in groups)


def role_yaml(text, crds=()):
    by_group = {}
    for group, resource in types_read(text, crds):
        by_group.setdefault(group, set()).add(resource)
    out = ["# Read-only access for tp-pre.sh: get and list of the types it reads.",
           "# No Secret and no ConfigMap. nodes/proxy gives the used size of each claim.",
           "# --count-files and the reads inside running pods also need create on pods/exec,",
           "# which this file does not grant (README, Permissions).",
           "apiVersion: rbac.authorization.k8s.io/v1", "kind: ClusterRole", "metadata:",
           "  name: %s" % ROLE_NAME, "rules:"]
    for group in sorted(by_group):
        out.append('- apiGroups: ["%s"]' % group)
        out.append("  resources: [%s]" % ", ".join(sorted(by_group[group])))
        out.append('  verbs: ["get", "list"]')
    out += ['- apiGroups: [""]', "  resources: [nodes/proxy]", '  verbs: ["get"]']
    return "\n".join(out) + "\n"


if __name__ == "__main__":
    with open(sys.argv[1]) as handle:
        script = handle.read()
    names = [line.strip().split("/", 1)[-1] for line in sys.stdin if line.strip()]
    sys.stdout.write(role_yaml(script, names))
TP_ROLE_PY
)
# BEGIN file-only
if $TP_PRINT_ROLE; then
  _crds=$($K get crd -o name) || { echo "the CustomResourceDefinitions of the cluster could not be listed" >&2; exit 1; }
  _types=$($K api-resources --namespaced=true --verbs=list -o name) || { echo "the resource types of the cluster could not be listed" >&2; exit 1; }
  printf '%s\n%s\n' "$_crds" "$_types" | python3 -I -c "$TP_ROLE_PY" "$0"
  exit $?
fi
# END file-only

HAVE_JQ=false; command -v jq >/dev/null 2>&1 && HAVE_JQ=true

# tr -c replaces every character NOT in the set, and the trailing newline is
# one of them — so the context came out as "mycluster-" and the files as
# "tp-pre-mycluster--<date>". Strip the newline first, then squeeze and trim.
CTX=$($K config current-context 2>/dev/null | tr -d '\n' \
      | tr -c 'a-zA-Z0-9_.-' '-' | sed 's/-\{1,\}$//')
[ -n "$CTX" ] || CTX=cluster
STAMP=$(date +%Y%m%d-%H%M)
OUT="tp-pre-${CTX}-${STAMP}.txt"
CSV="tp-pre-${CTX}-${STAMP}.csv"
# fd 3 is the terminal, kept BEFORE stdout is teed into the report. Everything
# written to it is seen by whoever is running this and lands in no file — that
# is where the run prints its last section.
exec 3>&1
# tee outlives a cut: killed first, it would end the script with SIGPIPE
# instead of the signal that was sent. It ends when the script closes the pipe.
exec > >(trap '' INT TERM HUP; exec tee "$OUT") 2>&1

# provisioned, free, used — all in bytes; used 0 means "it could not be seen".
# A function rather than an inline if, so the three verdicts can be exercised
# without an array: this is the sentence a proposal gets written from, and
# getting it backwards is worse than not printing it.
tp_fit_verdict() {
  _prov=$1; _free=$2
  if [ "$_free" -ge "$_prov" ]; then
    echo "   FITS even if every claim were thick-provisioned."
  else
    echo "   *** DOES NOT FIT ON PROVISIONED SIZE ***"
    echo "     The sum of the claim capacities is larger than the free space."
    echo "     Occupied bytes are not used here: they are measured after storage"
    echo "     efficiency, and a copy may move more."
  fi
}

# ── A READ THAT FAILED IS NOT AN ABSENCE ────────────────────────────────────
#
# Every read below that goes through tp_read keeps three answers apart: it
# answered, the resource type does not exist on this cluster (an absence), or
# the read failed (RBAC, an unreachable API, a timeout). The third is printed
# as "unknown ... could not be read (<why>)", taken from the command's own
# stderr or its exit status, and is counted in the closing lines. It is never
# printed as "none" or as 0. The script goes on after it, and its own exit
# status stays 0.
#
# tp_read <what> <outfile> <command...>
# BEGIN tp_read helpers (the tests lift this block, so keep it self-contained)
#   returns 0 answered, 1 failed (and says so), 2 the resource type is absent
TP_RUN=$$
TP_RD_DIR=$(mktemp -d 2>/dev/null || echo "")
TP_RD="${TP_RD_DIR:-/tmp}"
TP_UNREAD_LOG="$TP_RD/tp-unread.$TP_RUN.log"
: > "$TP_UNREAD_LOG" 2>/dev/null || TP_UNREAD_LOG=/dev/null
tp_why_of() {
  _y=$(grep -v '^[[:space:]]*$' "$1" 2>/dev/null | tail -n 1)
  # Long reasons are cut on a word, never in the middle of one.
  if [ "${#_y}" -gt 160 ]; then
    _y="$(printf '%s' "$_y" | cut -c1-160 | sed 's/[[:space:]][^[:space:]]*$//') …"
  fi
  [ -n "$_y" ] || _y="exit status $2"
  printf '%s' "$_y"
}
tp_note_unread() {
  printf '%s\t%s\n' "$1" "$2" >> "$TP_UNREAD_LOG" 2>/dev/null
}
tp_read() {
  _w=$1; _o=$2; shift 2
  TP_WHY=""
  _e="${_o}.err"
  "$@" >"$_o" 2>"$_e"; _rc=$?
  if [ "$_rc" -eq 0 ]; then rm -f "$_e"; return 0; fi
  if grep -qiE "doesn't have a resource type|the server could not find the requested resource|no matches for kind|\(NotFound\)" "$_e" 2>/dev/null; then
    rm -f "$_e"; : > "$_o"; TP_WHY="the API has no such resource"; return 2
  fi
  _y=$(tp_why_of "$_e" "$_rc"); rm -f "$_e"; : > "$_o"; TP_WHY=$_y
  tp_note_unread "$_w" "$_y"
  [ -n "${TP_RD_QUIET:-}" ] || printf '   unknown: %s could not be read (%s).\n' "$_w" "$_y"
  return 1
}
# tp_show <what> <command...>: the same, and the rows are printed indented.
# Returns what tp_read returns, so the caller can say "absent" itself.
tp_show() {
  _what=$1; shift
  tp_read "$_what" "$TP_RD/tp-show.$TP_RUN" "$@"; _src=$?
  if [ "$_src" -eq 0 ] && [ -s "$TP_RD/tp-show.$TP_RUN" ]; then sed 's/^/   /' "$TP_RD/tp-show.$TP_RUN"; fi
  rm -f "$TP_RD/tp-show.$TP_RUN"
  return $_src
}
# The number of reads that failed, for the closing lines.
tp_unread_count() { if [ -s "$TP_UNREAD_LOG" ]; then sort -u "$TP_UNREAD_LOG" | wc -l | tr -d ' '; else echo 0; fi; }
# Why the owners of a namespace could not be worked out, or nothing when they
# could. tp_operator_owners runs inside command substitutions, so it cannot
# print a line of its own without that line being read as an operator. It
# leaves the reason in a file, and the caller asks for it.
tp_owners_why() {
  head -n 1 "$TP_RD/tp-owners.$TP_RUN.$1" 2>/dev/null
}
# tp_can_i <what> <kubectl auth can-i arguments...>
# Prints yes or no when the API answered, and says it could not be read when it
# did not. `can-i` exits 1 for "no", so the exit status alone cannot tell.
tp_can_i() {
  _cw=$1; shift
  _cout=$($K auth can-i "$@" 2>"$TP_RD/tp-cani.$TP_RUN"); _crc=$?
  _cout=$(printf '%s\n' "$_cout" | grep -E '^(yes|no)' | head -n 1)
  if [ -n "$_cout" ]; then rm -f "$TP_RD/tp-cani.$TP_RUN"; echo "$_cout"; return 0; fi
  _cy=$(tp_why_of "$TP_RD/tp-cani.$TP_RUN" "$_crc"); rm -f "$TP_RD/tp-cani.$TP_RUN"
  tp_note_unread "$_cw" "$_cy"
  echo "unknown ($_cw could not be read: $_cy)"
}
# END tp_read helpers

# ── NOTHING OF WHAT WAS READ STAYS BEHIND ───────────────────────────────────
# What is read is kept for the length of the run, with labels and annotations
# the report does not carry. It all lives under one directory (TMPDIR points
# there, so every mktemp and every child's temporary file is inside) and that
# directory is removed on the way out, however the run ends: finished, Ctrl-C,
# killed, or the terminal closed. A signal is handled once the command running
# at that moment has ended, so nothing writes after the removal.
if [ -n "$TP_RD_DIR" ]; then export TMPDIR="$TP_RD_DIR"; fi
tp_cleanup() {
  trap '' INT TERM HUP PIPE
  if [ -n "${TP_RD_DIR:-}" ]; then
    rm -rf "$TP_RD_DIR"
  else
    rm -rf /tmp/tp-*."${TP_RUN:-$$}" /tmp/tp-*."${TP_RUN:-$$}".* 2>/dev/null
  fi
}
# A run that is cut also takes the files it had started to write, and only
# those: what was already in the directory before it started is left alone.
TP_BEFORE="|$(printf '%s|' tp-pre-* tp-bench-* tp-estimate-*)"
tp_drop_outputs() {
  local f
  for f in tp-pre-* tp-bench-* tp-estimate-*; do
    [ -f "$f" ] || continue
    case "$f" in
      "tp-pre-${CTX:-}-${STAMP:-}"[.-]*) rm -f "$f" ;;
      *.sh) ;;
      *) case "$TP_BEFORE" in *"|$f|"*) ;; *) rm -f "$f" ;; esac ;;
    esac
  done
}
# Ends the run (in the pasted form, its subshell) with the signal's status.
tp_cut() { tp_cleanup; tp_drop_outputs; exit "$1"; }
trap tp_cleanup EXIT
trap 'tp_cut 130' INT
trap 'tp_cut 143' TERM
trap 'tp_cut 129' HUP
trap 'tp_cut 141' PIPE

# ── EACH TYPE IS READ FROM THE CLUSTER ONCE A RUN ───────────────────────────
# From here on $K is a shim in front of the client: a list is read by pages,
# trimmed as it arrives and kept in the scratch directory, split by namespace,
# and every later `get` of it is answered from there. So the number of requests
# does not grow with the number of namespaces. Without python3 (or with
# TP_NO_CACHE=1) $K stays the client itself.
TP_CLI=$K
TP_NS_FILE=""
if command -v python3 >/dev/null 2>&1 && [ -n "$TP_RD_DIR" ] && [ "${TP_NO_CACHE:-}" != "1" ]; then
  mkdir -p "$TP_RD_DIR/cache"
  cat > "$TP_RD_DIR/tp-kc" <<'TP_KC_PY'
"""The one door to the cluster for tp-pre.sh: each type is read once a run.

Called as the client itself. A list it knows is read by pages, trimmed as it
arrives, kept on the jump host's scratch directory split by namespace, and every
later `get` of it is answered from there. Anything else goes to the real client.
Read only: it adds no verb of its own but `get`.
"""
import io
import json
import os
import re
import subprocess
import sys

CLI = os.environ["TP_CLI"]
BASE = os.environ["TP_CACHE_DIR"]
TIMEOUT = int(os.environ.get("TP_READ_TIMEOUT") or 300)
PAGE = int(os.environ.get("TP_PAGE_SIZE") or 500)

# name the list is asked by, path of its pages, lives in namespaces, other names
TYPES = (
    ("pods", "/api/v1/pods", True, "pod po"),
    ("persistentvolumeclaims", "/api/v1/persistentvolumeclaims", True, "persistentvolumeclaim pvc"),
    ("persistentvolumes", "/api/v1/persistentvolumes", False, "persistentvolume pv"),
    ("events", "/api/v1/events", True, "event"),
    ("services", "/api/v1/services", True, "service svc"),
    ("namespaces", "/api/v1/namespaces", False, "namespace ns"),
    ("nodes", "/api/v1/nodes", False, "node"),
    ("replicationcontrollers", "/api/v1/replicationcontrollers", True, "replicationcontroller rc"),
    ("deployments.apps", "/apis/apps/v1/deployments", True, "deployments deployment deploy"),
    ("statefulsets.apps", "/apis/apps/v1/statefulsets", True, "statefulsets statefulset sts"),
    ("daemonsets.apps", "/apis/apps/v1/daemonsets", True, "daemonsets daemonset ds"),
    ("replicasets.apps", "/apis/apps/v1/replicasets", True, "replicasets replicaset rs"),
    ("jobs.batch", "/apis/batch/v1/jobs", True, "jobs job"),
    ("cronjobs.batch", "/apis/batch/v1/cronjobs", True, "cronjobs cronjob"),
    ("storageclasses.storage.k8s.io", "/apis/storage.k8s.io/v1/storageclasses", False, "storageclasses storageclass sc"),
    ("csidrivers.storage.k8s.io", "/apis/storage.k8s.io/v1/csidrivers", False, "csidrivers csidriver"),
    ("volumeattachments.storage.k8s.io", "/apis/storage.k8s.io/v1/volumeattachments", False, "volumeattachments volumeattachment"),
    ("ingresses.networking.k8s.io", "/apis/networking.k8s.io/v1/ingresses", True, "ingresses ingress"),
    ("horizontalpodautoscalers.autoscaling", "/apis/autoscaling/v2/horizontalpodautoscalers", True, "horizontalpodautoscalers hpa"),
    ("poddisruptionbudgets.policy", "/apis/policy/v1/poddisruptionbudgets", True, "poddisruptionbudgets pdb"),
    ("tridentbackendconfigs.trident.netapp.io", None, True, "tridentbackendconfigs tbc"),
    ("tridentbackends.trident.netapp.io", None, True, "tridentbackends tbe"),
    ("tridentvolumes.trident.netapp.io", None, True, "tridentvolumes"),
    ("virtualmachines.kubevirt.io", None, True, "virtualmachines virtualmachine vm"),
    ("virtualmachineinstances.kubevirt.io", None, True, "virtualmachineinstances vmi"),
    ("volumesnapshotclasses.snapshot.storage.k8s.io", None, False, "volumesnapshotclasses volumesnapshotclass"),
)
NAMES, PATHS, SPACED = {}, {}, {}
for _n, _p, _s, _a in TYPES:
    for _w in [_n] + _a.split():
        NAMES[_w] = _n
    PATHS[_n], SPACED[_n] = _p, _s

CRD_JSONPATH = ('jsonpath={range .items[*]}{.metadata.name}{"\\t"}{.spec.group}{"\\t"}{.spec.names.kind}{"\\t"}'
                '{.spec.versions[*].name}{"\\t"}{.metadata.labels.app\\.kubernetes\\.io/version}{"\\t"}{.spec.scope}{"\\n"}{end}')


def safe(key):
    return re.sub(r"[^A-Za-z0-9._-]", "_", key)[:180]


def path_of(*parts):
    return os.path.join(BASE, *parts)


def write(path, text):
    with io.open(path + ".tmp", "w", encoding="utf-8") as fh:
        fh.write(text)
    os.rename(path + ".tmp", path)


def read(path):
    with io.open(path, "r", encoding="utf-8") as fh:
        return fh.read()


def record(args):
    """Every command that reaches the cluster, in the order it was sent."""
    try:
        with io.open(path_of("requests.log"), "a", encoding="utf-8") as fh:
            fh.write(" ".join(args).replace("\n", " ") + "\n")
    except (IOError, OSError):
        pass


def client(args, timeout=TIMEOUT):
    record(args)
    try:
        p = subprocess.run([CLI] + args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           encoding="utf-8", errors="replace", timeout=timeout)
    except subprocess.TimeoutExpired:
        return 124, "", "timeout\n"
    return p.returncode, p.stdout, p.stderr


def out(text, err="", rc=0):
    # Bytes, so a jump host with LANG=C prints any name.
    sys.stdout.buffer.write(text.encode("utf-8", "replace"))
    sys.stderr.buffer.write(err.encode("utf-8", "replace"))
    sys.stdout.flush()
    sys.stderr.flush()
    raise SystemExit(rc)


def passthrough(args):
    record(args)
    sys.stdout.flush()
    os.execvp(CLI, [CLI] + args)


def kept(args):
    """The same command is sent to the cluster once: its answer is kept."""
    key = path_of("once", safe(" ".join(args)) + ".%d" % (hash_of(" ".join(args))))
    if not os.path.exists(key):
        write(key, json.dumps(list(client(args))))
    return json.loads(read(key))


def once(args):
    rc, text, err = kept(args)
    out(text, err, rc)


def hash_of(text):
    value = 0
    for c in text:
        value = (value * 131 + ord(c)) % 1000000007
    return value


def crd_map():
    """{any name of a custom resource: (get name, path of its pages or None, namespaced)}"""
    found = {}
    rc, text, _err = kept(["get", "customresourcedefinitions.apiextensions.k8s.io", "-o", CRD_JSONPATH])
    for line in text.splitlines() if rc == 0 else []:
        f = line.split("\t")
        if len(f) < 4 or "." not in f[0]:
            continue
        name, group, kind, versions = f[0], f[1], f[2], f[3].split()
        plural = name.split(".", 1)[0]
        spaced = len(f) < 6 or f[5] != "Cluster"
        path = "/apis/%s/%s/%s" % (group, versions[0], plural) if versions else None
        entry = (name, path, spaced)
        for word in (name, "%s.%s" % (kind, group), "%s.%s" % (kind.lower(), group)):
            found[word] = entry
    return found


def resolve(word):
    """(get name, path or None, namespaced) of a resource word."""
    if word in NAMES:
        name = NAMES[word]
        if PATHS[name] is None:
            entry = crd_map().get(name)
            return (name, entry[1] if entry else None, SPACED[name])
        return (name, PATHS[name], SPACED[name])
    if "." in word:
        entry = crd_map().get(word)
        if entry:
            return entry
    return (word, None, True)


# ── what is dropped on arrival: nothing here is read by anything below ───────
HEAVY = ("env", "envFrom", "livenessProbe", "readinessProbe", "startupProbe", "lifecycle")
LAST_APPLIED = "kubectl.kubernetes.io/last-applied-configuration"


CLAIM_NAMES = None
CLAIM_NAMESPACES = set()


def claim_names():
    """The names of the claims, or None when the cluster-wide list is not readable."""
    global CLAIM_NAMES
    if CLAIM_NAMES is None:
        lists, status, _spaced = ensure("persistentvolumeclaims")
        if status["rc"]:
            return None
        claims = [o.get("metadata") or {} for o in items_of(document(lists))]
        CLAIM_NAMES = set(m.get("name") for m in claims)
        CLAIM_NAMESPACES.update(m.get("namespace") for m in claims)
    return CLAIM_NAMES


def names_by_value(text):
    """The names a value says by itself: not a text with spaces, and not a part of
    a path, save `pvc://name/...` and `namespace/name`."""
    if re.search(r"\s", text):
        return set()
    said = []
    for chunk in re.split(r"[^A-Za-z0-9._:/-]+", text):
        uri, pair = re.match(r"pvc://([A-Za-z0-9._-]+)(?:/|$)", chunk), chunk.split("/")
        if uri:
            said.append(uri.group(1))
        elif "/" not in chunk:
            said += re.split(r"[^A-Za-z0-9._-]+", chunk)
        elif len(pair) == 2 and pair[0] in CLAIM_NAMESPACES:
            said += pair
    return set(x.strip(".") for x in said)


def names_in_env(container):
    """An environment value never reaches the disk. What is kept of it is which
    claim names it writes, and whether it says them by itself."""
    env = [(i, e["value"]) for i, e in enumerate(container.get("env") or [])
           if isinstance(e, dict) and isinstance(e.get("value"), str)]
    if not env:
        return
    wanted = claim_names()
    if wanted is None:
        container["envSkipped"] = True
        return
    found = []
    for i, value in env:
        text = value.strip()
        for part in set(x.strip(".") for x in re.split(r"[^A-Za-z0-9._-]+", text)):
            if part in wanted:
                found.append({"at": i, "name": part, "whole": part in names_by_value(text)})
    if found:
        container["envNames"] = found


def trim_spec(spec):
    if isinstance(spec, dict):
        for field in ("containers", "initContainers", "ephemeralContainers"):
            for c in spec.get(field) or []:
                if isinstance(c, dict):
                    names_in_env(c)
                    for k in HEAVY:
                        c.pop(k, None)


def trim(o, kind):
    meta = o.get("metadata")
    if isinstance(meta, dict):
        if meta.get("managedFields"):
            meta["managedFields"] = [{"manager": m.get("manager")} for m in meta["managedFields"] if isinstance(m, dict)]
        if isinstance(meta.get("annotations"), dict):
            meta["annotations"].pop(LAST_APPLIED, None)
    spec = o.get("spec")
    if kind == "Pod":
        trim_spec(spec)
        st = o.get("status")
        if isinstance(st, dict):
            kept = {k: st[k] for k in ("phase", "startTime", "podIP") if k in st}
            if st.get("conditions"):
                kept["conditions"] = [{"type": c.get("type"), "status": c.get("status")} for c in st["conditions"]]
            o["status"] = kept
    elif isinstance(spec, dict):
        trim_spec((spec.get("template") or {}).get("spec") if isinstance(spec.get("template"), dict) else None)
        job = (spec.get("jobTemplate") or {}).get("spec") if isinstance(spec.get("jobTemplate"), dict) else None
        trim_spec(((job or {}).get("template") or {}).get("spec"))
    return o


class Lists(object):
    """The cached list of one type: one file of everything, one per namespace."""

    def __init__(self, key):
        self.dir = path_of("lists", safe(key))
        os.makedirs(os.path.join(self.dir, "ns"), exist_ok=True)
        self.status = os.path.join(self.dir, "status")
        self.started = set()

    def append(self, path, rows):
        new = path not in self.started
        self.started.add(path)
        with io.open(path, "w" if new else "a", encoding="utf-8") as fh:
            fh.write('{"apiVersion": "v1", "kind": "List", "items": [\n' if new else ",\n")
            fh.write(",\n".join(rows))

    def add(self, items, kind, api):
        rows, by_ns = [], {}
        for o in items:
            o.setdefault("kind", kind)
            o.setdefault("apiVersion", api)
            text = json.dumps(trim(o, o.get("kind")))
            rows.append(text)
            ns = (o.get("metadata") or {}).get("namespace")
            if ns:
                by_ns.setdefault(ns, []).append(text)
        if rows:
            self.append(os.path.join(self.dir, "all.json"), rows)
        for ns, part in by_ns.items():
            self.append(os.path.join(self.dir, "ns", safe(ns) + ".json"), part)

    def close(self, rc, err, how):
        if not self.started:
            write(os.path.join(self.dir, "all.json"), '{"apiVersion": "v1", "kind": "List", "items": []}\n')
        for path in self.started:
            with io.open(path, "a", encoding="utf-8") as fh:
                fh.write("\n]}\n")
        write(self.status, json.dumps({"rc": rc, "err": err, "how": how}))
        if not rc:
            write(os.path.join(self.dir, "ok"), "")


KINDS = {"pods": "Pod", "deployments.apps": "Deployment", "statefulsets.apps": "StatefulSet",
         "daemonsets.apps": "DaemonSet", "replicasets.apps": "ReplicaSet", "jobs.batch": "Job",
         "cronjobs.batch": "CronJob", "persistentvolumeclaims": "PersistentVolumeClaim",
         "persistentvolumes": "PersistentVolume", "namespaces": "Namespace", "nodes": "Node"}


def pages(lists, path, query, kind):
    """True read by pages, False the first page was not served, or an error."""
    cont, first = "", True
    while True:
        url = "%s?limit=%d%s" % (path, PAGE, query)
        if cont:
            url += "&continue=" + cont
        rc, text, err = client(["get", "--raw", url])
        data = None
        if rc == 0:
            try:
                data = json.loads(text)
                items = data["items"]
            except (ValueError, KeyError, TypeError):
                data = None
        if data is None:
            if first:
                return False
            lists.close(rc or 1, err or "unparseable page\n", "raw")
            return "error"
        api = data.get("apiVersion") or "v1"
        item_kind = (data.get("kind") or "")[:-4] if str(data.get("kind") or "").endswith("List") else kind
        lists.add(items, item_kind or kind, api)
        first = False
        cont = (data.get("metadata") or {}).get("continue") or ""
        if not cont:
            return True


def ensure(word, query=""):
    """(Lists, status, namespaced) of a type, reading it the first time."""
    name, path, spaced = resolve(word)
    lists = Lists(name + query)
    if not os.path.exists(lists.status):
        got = pages(lists, path, query, KINDS.get(name, "")) if path else False
        if got is True:
            lists.close(0, "", "raw")
        elif got is False:
            lists.started = set()
            args = ["get", name] + (["-A"] if spaced else []) + ["-o", "json"]
            # Kept: the same question asked again is answered from here.
            rc, text, err = kept(args)
            items = []
            if rc == 0:
                try:
                    data = json.loads(text)
                    items = data["items"] if isinstance(data.get("items"), list) else [data]
                except (ValueError, KeyError, TypeError, AttributeError):
                    rc, err = 1, "unparseable list\n"
            text = None
            lists.add(items, KINDS.get(name, ""), "v1")
            lists.close(rc, err, "get")
    return lists, json.loads(read(lists.status)), spaced


def document(lists, ns=None):
    path = os.path.join(lists.dir, "all.json") if ns is None else os.path.join(lists.dir, "ns", safe(ns) + ".json")
    if not os.path.exists(path):
        return '{"apiVersion": "v1", "kind": "List", "items": []}\n'
    return read(path)


def rows_of(text):
    return [line.rstrip(",") for line in text.splitlines()[1:-1] if line.strip()]


def items_of(text):
    return json.loads(text)["items"]


# ── the two table forms the script asks for ────────────────────────────────
def walk(obj, path):
    found = [obj]
    for part, index in re.findall(r"\.((?:\\.|[^.\[])+)(\[\*\]|\[\d+\])?", path):
        part = part.replace("\\", "")
        nxt = []
        for o in found:
            v = o.get(part) if isinstance(o, dict) else None
            if v is None:
                continue
            if index == "[*]":
                nxt.extend(v if isinstance(v, list) else [])
            elif index:
                i = int(index[1:-1])
                if isinstance(v, list) and len(v) > i:
                    nxt.append(v[i])
            else:
                nxt.append(v)
        found = nxt
    return found


def cell(v):
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (list, dict)):
        return json.dumps(v)
    return str(v)


def table(items, spec, headers, spaced_all):
    if spec is None:
        cols = [("NAMESPACE", ".metadata.namespace")] if spaced_all else []
        cols += [("NAME", ".metadata.name"), ("STATUS", ".status.phase")]
    else:
        cols = [tuple(c.split(":", 1)) for c in spec.split(",")]
    rows = [[h for h, _p in cols]] if headers else []
    for o in items:
        rows.append([",".join(cell(v) for v in walk(o, p)) or "<none>" for _h, p in cols])
    if not rows:
        return ""
    widths = [max(len(r[i]) for r in rows) for i in range(len(cols))]
    return "".join("   ".join(c.ljust(widths[i]) for i, c in enumerate(r)).rstrip() + "\n" for r in rows)


def jsonpath_of(output):
    """The tokens of a `{range .items[*]}...{end}` expression, or None when it
    is anything this cannot evaluate exactly."""
    m = re.match(r"^jsonpath=\{range \.items\[\*\]\}(.*)\{end\}$", output, re.S)
    if not m or "?(" in output or "{range" in m.group(1):
        return None
    tokens, rest = [], m.group(1)
    while rest:
        t = re.match(r'\{"((?:[^"\\]|\\.)*)"\}|\{(\.[^{}]+)\}', rest)
        if not t:
            return None
        if t.group(2):
            tokens.append(("path", t.group(2)))
        else:
            tokens.append(("text", t.group(1).replace("\\n", "\n").replace("\\t", "\t")))
        rest = rest[t.end():]
    return tokens


def lines_of(items, tokens):
    return "".join("".join(v if k == "text" else " ".join(cell(x) for x in walk(o, v)) for k, v in tokens) for o in items)


def parse(args):
    """(words, name, namespace, everywhere, output, no_headers, selector) or None."""
    words, name, ns, everywhere, output, bare, selector = None, None, None, False, "", False, None
    i = 1
    while i < len(args):
        a = args[i]
        if a in ("-n", "--namespace") and i + 1 < len(args):
            ns, i = args[i + 1], i + 2
        elif a == "-o" and i + 1 < len(args):
            output, i = args[i + 1], i + 2
        elif a == "-l" and i + 1 < len(args):
            selector, i = args[i + 1], i + 2
        elif a in ("-A", "--all-namespaces"):
            everywhere, i = True, i + 1
        elif a in ("--no-headers", "--no-header"):
            bare, i = True, i + 1
        elif a.startswith("-"):
            return None
        elif words is None:
            words, i = a.split(","), i + 1
        elif name is None:
            name, i = a, i + 1
        else:
            return None
    return (words, name, ns, everywhere, output, bare, selector) if words else None


def raw(args, url):
    m = re.match(r"^/api/v1/nodes/[^/]+/proxy/stats/summary$", url)
    if m:
        once(args)
    base, _, query = url.partition("?")
    extra = "".join("&" + q for q in query.split("&") if q and not q.startswith("limit="))
    if "continue=" in extra or "limit=" not in query:
        once(args)
    word = next((n for n, p in PATHS.items() if p == base), None) or \
        next((e[0] for e in crd_map().values() if e[1] == base), None)
    if not word:
        passthrough(args)
    lists, status, _spaced = ensure(word, extra)
    if status["how"] != "raw" or status["rc"]:
        # As the client said it when the pages were not served.
        out("", status["err"] if status["rc"] else
            "Error from server (NotFound): the server could not find the requested resource\n", 1)
    out(document(lists))


def get(args):
    if args[1:2] == ["--raw"] and len(args) == 3:
        raw(args, args[2])
    parsed = parse(args)
    if not parsed:
        passthrough(args)
    words, name, ns, everywhere, output, bare, selector = parsed
    if words[0] in ("secrets", "configmaps"):
        passthrough(args)
    if words[0] in ("customresourcedefinitions.apiextensions.k8s.io", "crd", "crds",
                    "clusterserviceversions.operators.coreos.com"):
        once(args)
    custom = output.startswith("custom-columns=")
    tokens = jsonpath_of(output) if name is None else None
    field = re.match(r"^jsonpath=\{(\.[^{}]+)\}$", output) if name is not None else None
    if output not in ("", "json", "name") and not custom and tokens is None and field is None:
        once(args)
    if name is not None:
        if len(words) != 1 or words[0] in ("namespace", "ns", "namespaces") \
                or output not in ("", "json", "name") and not custom and field is None \
                or output == "" and words[0] in ("pod", "pods"):
            passthrough(args)
        lists, status, spaced = ensure(words[0])
        if status["rc"]:
            passthrough(args)
        hit = [o for o in items_of(document(lists, ns if spaced else None)) if (o.get("metadata") or {}).get("name") == name]
        if not hit:
            out("", 'Error from server (NotFound): %s "%s" not found\n' % (words[0], name), 1)
        if field is not None:
            out(" ".join(cell(v) for v in walk(hit[0], field.group(1))))
        if output == "json":
            out(json.dumps(hit[0], indent=4) + "\n")
        if custom:
            out(table(hit, output.split("=", 1)[1], not bare, False))
        out("%s/%s\n" % (words[0], name) if output == "name" else table(hit, None, not bare, False))
    if output == "name" or output == "" and not bare:
        once(args)
    rows = []
    for word in words:
        lists, status, spaced = ensure(word)
        if status["rc"]:
            # No such type: the same answer for every namespace, not asked again.
            if output == "json" and ("resource type" in status["err"] or "no matches for kind" in status["err"]
                                     or "could not find the requested resource" in status["err"]):
                out("", status["err"], status["rc"])
            # Refused for the whole cluster: a namespace may still be readable,
            # so the question goes as it was asked, and only once.
            once(args)
        rows += rows_of(document(lists, ns if spaced and ns and not everywhere else None))
    text = '{"apiVersion": "v1", "kind": "List", "items": [\n%s\n]}\n' % ",\n".join(rows)
    if output == "json" and not selector:
        out(text)
    items = (json.loads(r) for r in rows)
    if selector:
        want = dict(p.split("=", 1) for p in selector.split(",") if "=" in p)
        items = [o for o in items if all(((o.get("metadata") or {}).get("labels") or {}).get(k) == v
                                         for k, v in want.items())]
    if output == "json":
        out(json.dumps({"apiVersion": "v1", "kind": "List", "items": items}) + "\n")
    if tokens is not None:
        out(lines_of(items, tokens))
    if not rows:
        out("", "No resources found\n")
    out(table(items, output.split("=", 1)[1] if custom else None, not bare, everywhere))


def main():
    args = sys.argv[1:]
    for sub in ("once", "lists"):
        os.makedirs(path_of(sub), exist_ok=True)
    if args[:1] == ["get"]:
        get(args)
    if args[:2] == ["auth", "can-i"] or args[:1] == ["version"] or args[:1] == ["api-resources"]:
        once(args)
    passthrough(args)


if __name__ == "__main__":
    main()
TP_KC_PY
  cat > "$TP_RD_DIR/tp-ns" <<'TP_NS_PY'
"""Sections C and D of tp-pre.sh over what was already read, in one process.

The same lines and the same CSV rows the shell loops produce, without a jq and
a client per namespace. It loads the read shim as a module, so a list is read
once whoever asks. The shell loops remain for a host where the shim is off.
"""
import concurrent.futures
import importlib.machinery
import importlib.util
import json
import locale
import os
import re
import subprocess
import sys

# The file has no .py suffix, so the loader is named.
_loader = importlib.machinery.SourceFileLoader("tp_kc", os.environ["TP_KC_FILE"])
kc = importlib.util.module_from_spec(importlib.util.spec_from_loader("tp_kc", _loader))
_loader.exec_module(kc)

try:
    locale.setlocale(locale.LC_COLLATE, "")
except locale.Error:
    pass
UNREAD_LOG = os.environ.get("TP_UNREAD_LOG", os.devnull)
ABSENT = re.compile(r"doesn't have a resource type|the server could not find the requested resource|"
                    r"no matches for kind|\(NotFound\)", re.I)
CORE = ("ReplicaSet", "Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob", "Node")
OUR_KIND = os.environ.get("TP_OUR_OWN_KIND", "")
OUR_GROUP = os.environ.get("TP_OUR_OWN_GROUP", "")
CONVENTIONS = [(w.split("|") + [""])[:4] for w in os.environ.get("TP_OWNERSHIP_CONVENTIONS", "").split()]


def say(text=""):
    sys.stdout.buffer.write((text + "\n").encode("utf-8", "replace"))


def usort(lines):
    """`sort -u`, in the collation of this host."""
    return sorted(set(lines), key=lambda x: (locale.strxfrm(x), x))


def why_of(err, rc):
    lines = [x for x in err.splitlines() if x.strip()]
    why = lines[-1] if lines else ""
    if len(why) > 160:
        why = re.sub(r"\s\S*$", "", why[:160]) + " …"
    return why or "exit status %s" % rc


def failed(what, err, rc, quiet=False):
    """What tp_read does with a read that failed. -> "absent" or the reason."""
    if ABSENT.search(err):
        return "absent"
    why = why_of(err, rc)
    with open(UNREAD_LOG, "a") as fh:
        fh.write("%s\t%s\n" % (what, why))
    if not quiet:
        say("   unknown: %s could not be read (%s)." % (what, why))
    return why


NO_TYPE = re.compile(r"resource type|could not find the requested resource|no matches for kind")


def read_ns(words, ns):
    """(items or None, stderr, rc) of the lists of one namespace."""
    items = []
    for word in words.split(","):
        lists, status, spaced = kc.ensure(word)
        if status["rc"] and NO_TYPE.search(status["err"]):
            return None, status["err"], status["rc"]
        if status["rc"]:
            rc, text, err = kc.kept(["get", words, "-n", ns, "-o", "json"])
            if rc:
                return None, err, rc
            try:
                return json.loads(text)["items"], "", 0
            except (ValueError, KeyError, TypeError):
                return None, "unparseable list", 1
        items += [json.loads(r) for r in kc.rows_of(kc.document(lists, ns if spaced else None))]
    return items, "", 0


_BY_NAME = {}


def read_one(word, name, ns):
    """(object or None, stderr, rc) of one named resource."""
    lists, status, spaced = kc.ensure(word)
    if status["rc"] and NO_TYPE.search(status["err"]):
        return None, status["err"], status["rc"]
    if status["rc"]:
        rc, text, err = kc.kept(["get", word, name, "-n", ns, "-o", "json"])
        if rc:
            return None, err, rc
        try:
            return json.loads(text), "", 0
        except ValueError:
            return None, "unparseable object", 1
    key = (lists.dir, ns if spaced else None)
    if key not in _BY_NAME:
        _BY_NAME[key] = {(o.get("metadata") or {}).get("name"): o
                         for o in (json.loads(r) for r in kc.rows_of(kc.document(lists, key[1])))}
    hit = _BY_NAME[key].get(name)
    if hit is None:
        return None, 'Error from server (NotFound): %s "%s" not found' % (word, name), 1
    return hit, "", 0


def meta(o):
    return o.get("metadata") or {}


def alt(value, other):
    """jq's `//`."""
    return other if value is None or value is False else value


def pod_spec(o):
    return ((o.get("spec") or {}).get("template") or {}).get("spec") or {}


def claim_volumes(spec):
    return [v for v in spec.get("volumes") or [] if alt(v.get("persistentVolumeClaim"), None) is not None]


def holds_claim(w):
    return bool((w.get("spec") or {}).get("volumeClaimTemplates")) or bool(claim_volumes(pod_spec(w)))


def operator_refs(o):
    return [r for r in meta(o).get("ownerReferences") or [] if r.get("kind") not in CORE]


def group_of(api):
    return api.split("/")[0] if "/" in (api or "") else ""


def owners(ns, workloads, want, pods_reader):
    """(set of "kind\\tname\\thow", first reason it could not be worked out)."""
    out, whys = set(), []
    for w in workloads:
        if holds_claim(w) == want:
            for r in operator_refs(w):
                ours = r.get("kind") == OUR_KIND and (r.get("apiVersion") or "").split("/")[0] == OUR_GROUP
                out.add("%s\t%s\t%s" % (r.get("kind"), r.get("name"), "ours" if ours else "owns it"))
    if want:
        pods, err, rc = pods_reader()
        if pods is None:
            why = failed("the pods of namespace %s" % ns, err, rc, quiet=True)
            if why != "absent":
                whys.append("the pod list could not be read (%s)" % why)
        refs = usort("%s\t%s\t%s" % (r.get("apiVersion"), r.get("kind"), r.get("name"))
                     for p in pods or [] if claim_volumes(p.get("spec") or {}) for r in operator_refs(p))
        for ref in refs:
            api, kind, name = ref.split("\t")
            for _hop in range(4):
                obj, err, rc = read_one("%s.%s" % (kind, group_of(api)), name, ns)
                if obj is None:
                    why = failed("the custom resource %s/%s of namespace %s" % (kind, name, ns), err, rc, quiet=True)
                    if why != "absent":
                        whys.append("the owner of %s/%s could not be followed (%s)" % (kind, name, why))
                    break
                up = operator_refs(obj)
                if not up:
                    break
                api, kind, name = up[0].get("apiVersion") or "", up[0].get("kind"), up[0].get("name")
            how = "ours" if kind == OUR_KIND and api.split("/")[0] == OUR_GROUP else "owns it"
            out.add("%s\t%s\t%s" % (kind, name, how))
    for kind, res, namelabel, req in CONVENTIONS:
        if not kind:
            continue
        need = [x.split("=", 1) for x in req.split(",") if x]
        names = []
        for w in workloads:
            lab = meta(w).get("labels") or {}
            if holds_claim(w) == want and not operator_refs(w) and all(lab.get(n[0]) == n[1] for n in need):
                if lab.get(namelabel):
                    names.append(lab[namelabel])
        for name in usort(names):
            obj, err, rc = read_one(res, name, ns)
            if obj is not None:
                out.add("%s\t%s\tmanages it by label; no ownerReference" % (kind, name))
            else:
                why = failed("the custom resource %s/%s of namespace %s" % (res, name, ns), err, rc, quiet=True)
                if why != "absent":
                    whys.append("the custom resource %s/%s could not be confirmed (%s)" % (res, name, why))
    return out, (whys[0] if whys else "")


# ── section C ──────────────────────────────────────────────────────────────
LABEL_KEEP = ("app", "app.kubernetes.io/name", "app.kubernetes.io/instance", "app.kubernetes.io/component",
              "app.kubernetes.io/part-of", "app.kubernetes.io/managed-by", "app.kubernetes.io/version",
              "helm.sh/chart", "trident-port.io/role", "trident-port.io/root-claim")
ANNO_VALUE = ("backup.velero.io/backup-volumes", "volume.kubernetes.io/storage-provisioner",
              "volume.beta.kubernetes.io/storage-provisioner", "volume.kubernetes.io/selected-node",
              "pv.kubernetes.io/bind-completed", "pv.kubernetes.io/bound-by-controller", "meta.helm.sh/release-name",
              "meta.helm.sh/release-namespace", "argocd.argoproj.io/tracking-id", "cdi.kubevirt.io/storage.contentType",
              "trident.netapp.io/reclaimPolicy", "trident.netapp.io/snapshotPolicy", "trident.netapp.io/unixPermissions",
              "trident.netapp.io/exportPolicy", "trident.netapp.io/cloneFromPVC")
CLAIM_COLUMNS = ("NAME:.metadata.name,SC:.spec.storageClassName,MODE:.spec.volumeMode,ACCESS:.spec.accessModes,"
                 "SIZE:.status.capacity.storage,PHASE:.status.phase")


def text_of(v):
    return v if isinstance(v, str) else json.dumps(v, separators=(",", ":"))


def holder_of(claim, workloads, pods):
    for w in workloads:
        if w.get("kind") == "StatefulSet":
            for t in (w.get("spec") or {}).get("volumeClaimTemplates") or []:
                if re.search("^%s-%s-[0-9]+$" % (meta(t).get("name"), meta(w).get("name")), claim):
                    return "StatefulSet/%s" % meta(w).get("name"), "StatefulSet", "true", "PV-SWAP"
    for w in workloads:
        if not (w.get("spec") or {}).get("volumeClaimTemplates"):
            for v in pod_spec(w).get("volumes") or []:
                if (v.get("persistentVolumeClaim") or {}).get("claimName") == claim:
                    return ("%s/%s" % (w.get("kind"), meta(w).get("name")), w.get("kind"), "false",
                            "scale-to-zero (every node)" if w.get("kind") == "DaemonSet" else "scale-to-zero")
    for p in pods:
        for v in (p.get("spec") or {}).get("volumes") or []:
            if (v.get("persistentVolumeClaim") or {}).get("claimName") == claim:
                refs = meta(p).get("ownerReferences") or []
                if not refs:
                    return "Pod/%s" % meta(p).get("name"), "Pod", "false", "delete (bare pod, no controller)"
                return "%s/%s" % (refs[0].get("kind"), refs[0].get("name")), refs[0].get("kind"), "false", "-"
    return "-", "-", "false", "-"


def csv_row(ns, c, workloads, pods, sc_tbc, sc_fs, sc_why):
    m, spec = meta(c), c.get("spec") or {}
    name = m.get("name")
    holder, kind, template, cutover = holder_of(name, workloads, pods)
    mounted = "|".join(meta(p).get("name") for p in pods for v in (p.get("spec") or {}).get("volumes") or []
                       if (v.get("persistentVolumeClaim") or {}).get("claimName") == name)
    scn = alt(spec.get("storageClassName"), "")
    labels = "|".join("%s=%s" % (k, text_of(v)) if k in LABEL_KEEP else "%s=<omitted>" % k
                      for k, v in (m.get("labels") or {}).items())
    annos = "|".join("%s=%s" % (k, re.sub(r"[\r\n]+", " ", text_of(v))) if k in ANNO_VALUE else "%s=<omitted>" % k
                     for k, v in (m.get("annotations") or {}).items()
                     if k != "kubectl.kubernetes.io/last-applied-configuration")
    size = alt(((c.get("status") or {}).get("capacity") or {}).get("storage"),
               alt(((spec.get("resources") or {}).get("requests") or {}).get("storage"), "-"))
    other = sc_why or "-"
    row = [ns, name, alt(spec.get("storageClassName"), "-"), alt(spec.get("volumeMode"), "Filesystem"),
           "|".join(spec.get("accessModes") or []), size, holder, kind, template, cutover, mounted or "-",
           alt(spec.get("volumeName"), "-"), alt(sc_tbc.get(scn), other), alt(sc_fs.get(scn), other),
           labels or "-", annos or "-"] + ["unknown"] * 27
    return ",".join('"%s"' % text_of(v).replace('"', '""') for v in row)


def section_c(namespaces, csv_path):
    sc_tbc = json.loads(os.environ.get("TP_SC_TBC_MAP") or "{}")
    sc_fs = json.loads(os.environ.get("TP_SC_FSTYPE_MAP") or "{}")
    sc_why = os.environ.get("TP_SC_WHY", "")
    csv = open(csv_path, "ab")
    for ns in namespaces:
        say()
        say("── %s %s" % (ns, "─" * 57))
        claims, err, rc = read_ns("pvc", ns)
        claims_why = None
        if claims is None:
            claims_why = failed("the claims of namespace %s" % ns, err, rc)
        else:
            for line in kc.table(claims, CLAIM_COLUMNS, False, False).splitlines():
                say("   " + line)
        say("   workloads:")
        workloads, err_workloads, rc_workloads = read_ns("deploy,sts,ds", ns)
        unread_workloads = workloads is None
        if unread_workloads:
            failed("the workloads of namespace %s" % ns, err_workloads, rc_workloads)
        workloads = workloads or []
        for w in workloads:
            spec, st = w.get("spec") or {}, w.get("status") or {}
            replicas, ready = alt(spec.get("replicas"), 1), alt(st.get("readyReplicas"), 0)
            vct = spec.get("volumeClaimTemplates") or []
            say("     %s/%s  replicas=%s%s  owner=%s%s" % (
                w.get("kind"), meta(w).get("name"), replicas,
                "  (%s actually ready)" % ready if ready != replicas else "",
                ",".join(r.get("kind") for r in meta(w).get("ownerReferences") or []),
                "  vct=%s  -> PV-SWAP cutover" % ",".join(meta(t).get("name") for t in vct) if vct else ""))
        pods_read = read_ns("pods", ns)
        found, why = owners(ns, workloads, True, lambda: pods_read)
        if unread_workloads:
            why = "the workload list could not be read (%s)" % why_of(err_workloads, rc_workloads)
        theirs = usort(x for x in found if x.split("\t")[2] != "ours") if not unread_workloads else []
        if why:
            say("   unknown: whether an operator owns anything here, because %s." % why)
        if theirs:
            say("     *** OPERATOR-OWNED: the stop goes through its custom resource ***")
            for x in theirs:
                k, n, how = x.split("\t")
                say("       %s/%s   %s" % (k, n, how))
        pods, err, rc = pods_read
        if pods is None:
            failed("the pods of namespace %s" % ns, err, rc)
        pods = pods or []
        say("   what mounts what:")
        for p in pods:
            for v in claim_volumes(p.get("spec") or {}):
                say("     %s -> %s" % (meta(p).get("name"), v["persistentVolumeClaim"].get("claimName")))
        jobs, err, rc = read_ns("cronjob,job", ns)
        if jobs is None:
            failed("the CronJobs and Jobs of namespace %s" % ns, err, rc)
        scheduled = []
        for w in jobs or []:
            spec = w.get("spec") or {}
            jt = (((spec.get("jobTemplate") or {}).get("spec") or {}).get("template") or {}).get("spec") or {}
            for v in (jt.get("volumes") or []) + (pod_spec(w).get("volumes") or []):
                if alt(v.get("persistentVolumeClaim"), None) is None:
                    continue
                scheduled.append("     %s  <- %s/%s%s%s" % (
                    v["persistentVolumeClaim"].get("claimName"), w.get("kind"), meta(w).get("name"),
                    "  schedule: %s" % spec["schedule"] if spec.get("schedule") else "",
                    "  (SUSPENDED)" if spec.get("suspend") is True else ""))
        if scheduled:
            say("   *** HOLDS A CLAIM AND IS NOT ALWAYS RUNNING ***")
            for x in usort(scheduled):
                say(x)
            say("     Suspend these before the window. A CronJob that fires during")
            say("     the copy takes the claim from under it, and nothing above")
            say("     reports it because between firings there is no pod.")
        bare = ["     %s  held by pod/%s" % (v["persistentVolumeClaim"].get("claimName"), meta(p).get("name"))
                for p in pods if not meta(p).get("ownerReferences") for v in claim_volumes(p.get("spec") or {})]
        if bare:
            say("   *** BARE PODS — no controller owns these ***")
            for x in usort(bare):
                say(x)
            say("     Stopping one is a delete, and nothing brings it back.")
        subpaths = []
        for p in pods:
            spec = p.get("spec") or {}
            mine = [(v.get("name"), v["persistentVolumeClaim"].get("claimName")) for v in claim_volumes(spec)]
            for c in spec.get("containers") or []:
                for vm in c.get("volumeMounts") or []:
                    if alt(vm.get("subPath"), None):
                        subpaths += ["     %s is mounted at subPath %s" % (claim, vm["subPath"])
                                     for name, claim in mine if name == vm.get("name")]
        if subpaths:
            say("   mounted with a subPath:")
            for x in usort(subpaths):
                say(x)
        detail, err, rc = read_ns("pvc", ns)
        if detail is None:
            failed("the claim detail of namespace %s, so no CSV row was written for it" % ns, err, rc)
        for c in detail or []:
            csv.write((csv_row(ns, c, workloads, pods, sc_tbc, sc_fs, sc_why) + "\n").encode("utf-8", "replace"))
        if claims is None:
            failed("the claims of namespace %s (leftover check)" % ns, err or "unreadable", rc or 1)
        else:
            left = sum(1 for c in claims if "-tp-dest" in (meta(c).get("name") or ""))
            if left:
                say("   *** %d leftover -tp-dest claim(s) from an unfinished run ***" % left)
    csv.close()


# ── section D: who owns what, namespace by namespace ───────────────────────
def section_d(namespaces, out_dir):
    found, unclaimed, unread = [], [], []
    for ns in namespaces:
        workloads, err, rc = read_ns("deploy,sts,ds", ns)
        if workloads is None:
            why = failed("the workloads of namespace %s" % ns, err, rc, quiet=True)
            if why == "absent":
                with open(UNREAD_LOG) as fh:
                    last = (fh.read().splitlines() or ["\tno answer"])[-1]
                why = last.split("\t", 1)[-1] or "no answer"
            unread.append("   %s: the workload list could not be read (%s)" % (ns, why))
            continue
        mine, why = owners(ns, workloads, True, lambda: read_ns("pods", ns))
        if why:
            unread.append("   %s: %s" % (ns, why))
        found += ["%s\t%s" % (ns, x) for x in usort(mine)]
        other, _why = owners(ns, workloads, False, lambda: read_ns("pods", ns))
        unclaimed += ["%s\t%s\t%s" % (ns, x.split("\t")[0], x.split("\t")[1])
                      for x in usort(other) if x.split("\t")[2] != "ours"]
    for name, lines in (("found", found), ("unclaimed", unclaimed), ("unread", unread)):
        with open(os.path.join(out_dir, "tp-owners-" + name), "wb") as fh:
            fh.write("".join(x + "\n" for x in lines).encode("utf-8", "replace"))


# ── section A: the memory each node has left ───────────────────────────────
UNITS = {"": 1, "m": 0.001, "k": 1e3, "M": 1e6, "G": 1e9, "T": 1e12, "P": 1e15, "E": 1e18, "Ki": 1024, "Mi": 1048576,
         "Gi": 1073741824, "Ti": 1099511627776, "Pi": 1125899906842624, "Ei": 1152921504606846976}


def qty(v):
    if v is None:
        return None
    m = re.match(r"^([0-9.]+(?:[eE][+-]?[0-9]+)?)([A-Za-z]*)$", text_of(v))
    if not m or m.group(2) not in UNITS:
        return None
    try:
        return float(m.group(1)) * UNITS[m.group(2)]
    except ValueError:
        return None


def requests_of(spec):
    def mem(c):
        return alt(qty(((c.get("resources") or {}).get("requests") or {}).get("memory")), 0)
    return max(sum(mem(c) for c in spec.get("containers") or []),
               max([mem(c) for c in spec.get("initContainers") or []] or [0]))


def node_memory(nodes_file, pods_file, metrics_file, pods_ok, threshold, copier):
    req, use = {}, {}
    with open(pods_file, "rb") as fh:
        first = fh.readline()
        if first.rstrip().endswith(b"["):
            pods = (json.loads(line.rstrip().rstrip(b",").decode("utf-8")) for line in fh
                    if line.strip() not in (b"]}", b""))
        else:
            pods = json.loads((first + fh.read()).decode("utf-8")).get("items") or []
        for p in pods:
            node = (p.get("spec") or {}).get("nodeName")
            if node and (p.get("status") or {}).get("phase") not in ("Succeeded", "Failed"):
                req[node] = req.get(node, 0) + requests_of(p.get("spec") or {})
    with open(metrics_file, "rb") as fh:
        for m in json.loads(fh.read().decode("utf-8")).get("items") or []:
            use[meta(m).get("name")] = qty((m.get("usage") or {}).get("memory"))
    with open(nodes_file, "rb") as fh:
        nodes = json.loads(fh.read().decode("utf-8"))["items"]

    def mib(v):
        return None if v is None else int(v // 1048576)

    def fit(free):
        if free is None:
            return "unknown"
        return "0" if free < threshold else str(int((free - threshold) // copier) + 1)

    for n in nodes:
        name = meta(n).get("name")
        alloc = mib(qty(((n.get("status") or {}).get("allocatable") or {}).get("memory")))
        r = mib(req.get(name, 0)) if pods_ok else None
        fr = alloc - r if alloc is not None and r is not None else None
        fm = alloc - mib(use[name]) if alloc is not None and use.get(name) is not None else None
        say("   %-22s allocatable %s, requested %s, free by requests %s, free now %s | XCP copiers: %s by requests, "
            "%s by free memory" % (name, "unknown" if alloc is None else "%d MiB" % alloc,
                                   "unknown" if r is None else "%d MiB" % r, "unknown" if fr is None else "%d MiB" % fr,
                                   "not available" if fm is None else "%d MiB" % fm, fit(fr),
                                   "not available" if fm is None else fit(fm)))


# ── nodes: which ones to ask, and one exec for each ────────────────────────
SAMPLE_ABOVE, PER_MODEL, PARALLEL = 100, 3, 8
POOL_LABELS = ("node.kubernetes.io/instance-type", "beta.kubernetes.io/instance-type", "eks.amazonaws.com/nodegroup",
               "cloud.google.com/gke-nodepool", "agentpool", "kubernetes.azure.com/agentpool",
               "machine.openshift.io/cluster-api-machineset", "karpenter.sh/nodepool", "pool")


def model_of(node):
    info = (node.get("status") or {}).get("nodeInfo") or {}
    lab = meta(node).get("labels") or {}
    return tuple([info.get(k) for k in ("kubeletVersion", "kernelVersion", "osImage", "architecture")]
                 + [lab.get(k) for k in POOL_LABELS]
                 + sorted(k for k in lab if k.startswith("node-role.kubernetes.io/")))


def pick(nodes_file, every):
    """Of the "pod\\tnode\\tphase" lines on stdin, the ones to look at. The
    first line says how many of how many."""
    lines = [x for x in sys.stdin.read().splitlines() if x.strip()]
    running = [x for x in lines if x.split("\t")[-1] == "Running"]
    chosen, models = running, {}
    if len(running) > SAMPLE_ABOVE and not every:
        try:
            with open(nodes_file, "rb") as fh:
                models = {meta(n).get("name"): model_of(n) for n in json.loads(fh.read().decode("utf-8"))["items"]}
        except (IOError, OSError, ValueError, KeyError):
            models = {}
        seen, chosen = {}, []
        for line in sorted(running, key=lambda x: x.split("\t")[1]):
            model = models.get(line.split("\t")[1])
            if seen.get(model, 0) < PER_MODEL:
                seen[model] = seen.get(model, 0) + 1
                chosen.append(line)
        say("%d\t%d\t%d" % (len(chosen), len(running), len(seen)))
    else:
        say("%d\t%d\t0" % (len(chosen), len(running)))
    for line in chosen:
        say(line)


PROBE_SHELL = """for m in dm_raid dm_mirror; do
  loaded=no; [ -d "/sys/module/$m" ] && loaded=yes
  present=unknown
  if command -v chroot >/dev/null 2>&1; then
    hyphenated=$(printf "%s" "$m" | tr "_" "-")
    said=$(chroot /host modinfo "$hyphenated" 2>&1) && present=yes || case "$said" in *[Mm]odule*"not found"*) present=no ;; esac
  fi
  printf "%s loaded=%s present=%s\\n" "$m" "$loaded" "$present"
done
nvme_dir=no; [ -d /etc/nvme ] && nvme_dir=yes
real=no; [ -f /etc/nvme/hostnqn ] && real=yes
hostprefixed=no; [ -f /host/etc/nvme/hostnqn ] && hostprefixed=yes
printf "nvme_dir=%s real=%s hostprefixed=%s\\n" "$nvme_dir" "$real" "$hostprefixed"
"""
PROBE_FILES = ["/proc/modules", "/etc/nvme/hostnqn", "/host/etc/nvme/hostnqn"]


def run_exec(args, timeout):
    kc.record(args)
    try:
        p = subprocess.run([kc.CLI] + args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           encoding="utf-8", errors="replace", timeout=timeout)
    except subprocess.TimeoutExpired:
        return 124, "", "timeout after %d s\n" % timeout
    return p.returncode, p.stdout, p.stderr


def put(path, text):
    with open(path, "wb") as fh:
        fh.write(text.encode("utf-8", "replace"))


def probe_one(out_dir, ns, pod, container, has_shell, timeout, node_debug):
    """One exec for what sections H and I ask of a node. -> the pod has a shell."""
    base = os.path.join(out_dir, pod)
    head = ["exec", "-n", ns, pod, "-c", container, "--"]
    if has_shell:
        rc, out, err = run_exec(head + ["sh", "-c", PROBE_SHELL], timeout)
        if not (rc and re.search("executable file.*not found", err, re.I)):
            lines = [x for x in out.splitlines() if x]
            put(base + ".h", "".join(x + "\n" for x in lines if not x.startswith("nvme_dir=")))
            put(base + ".i", "".join(x + "\n" for x in lines if x.startswith("nvme_dir=")))
            if rc:
                put(base + ".why", why_of(err, rc) + "\n")
            return True
    rc, out, err = run_exec(head + ["cat"] + PROBE_FILES, timeout)
    # One line per file that failed. "/host/etc/..." must not count as "/etc/...".
    said = dict((f, x) for f in PROBE_FILES for x in err.splitlines()
                if re.search(r"(?<![\w.-])" + re.escape(f) + r"(?![\w.-])", x))
    missing = [f for f, x in said.items() if "no such file" in x.lower()]
    broken = [f for f, x in said.items() if "no such file" not in x.lower()]
    if rc == 124 or (rc and not out and not missing and not broken):
        put(base + ".h", "")
        put(base + ".i", "")
        put(base + ".why", why_of(err, rc) + "\n")
        return False
    modules = [x.split()[0] for x in out.splitlines() if len(x.split()) > 2]
    if modules and "/proc/modules" not in missing + broken:
        put(base + ".h", "".join("%s loaded=%s present=unknown\n" % (m, "yes" if m in modules else "no")
                                 for m in ("dm_raid", "dm_mirror")))
    elif not node_debug:
        put(base + ".h", "nosh=unreadable\n")
    real, prefixed = PROBE_FILES[1], PROBE_FILES[2]
    if real in broken or prefixed in broken or (real in missing and prefixed in missing):
        put(base + ".i", "nosh=unreadable\n")
    else:
        put(base + ".i", "nvme_dir=yes real=%s hostprefixed=%s\n" % (
            "no" if real in missing else "yes", "no" if prefixed in missing else "yes"))
    return False


def probe(out_dir, ns, container, node_debug):
    pods = [x.split("\t")[0] for x in sys.stdin.read().splitlines() if x.strip()]
    if not pods:
        return
    os.makedirs(out_dir, exist_ok=True)
    timeout = int(os.environ.get("TP_NODE_EXEC_TIMEOUT") or 30)
    # The first node says whether the plugin image has a shell: the others are
    # not asked for one it lacks.
    has_shell = probe_one(out_dir, ns, pods[0], container, True, timeout, node_debug)
    with concurrent.futures.ThreadPoolExecutor(max_workers=PARALLEL) as pool:
        list(pool.map(lambda pod: probe_one(out_dir, ns, pod, container, has_shell, timeout, node_debug), pods[1:]))


def stats_nodes(pods_file, cap):
    """The nodes that mount claims, those with most first, up to ``cap``. The
    first line says how many of how many."""
    count = {}
    with open(pods_file, "rb") as fh:
        first = fh.readline()
        if first.rstrip().endswith(b"["):
            pods = (json.loads(line.rstrip().rstrip(b",").decode("utf-8")) for line in fh
                    if line.strip() not in (b"]}", b""))
        else:
            pods = json.loads((first + fh.read()).decode("utf-8")).get("items") or []
        for p in pods:
            node = (p.get("spec") or {}).get("nodeName")
            if node and (p.get("status") or {}).get("phase") not in ("Succeeded", "Failed") \
                    and claim_volumes(p.get("spec") or {}):
                count[node] = count.get(node, 0) + 1
    ordered = sorted(count, key=lambda n: (-count[n], n))
    asked = ordered[:cap] if cap else ordered
    say("%d %d" % (len(asked), len(ordered)))
    for node in asked:
        say(node)


def main():
    what, args = sys.argv[1], sys.argv[2:]
    for sub in ("once", "lists"):
        os.makedirs(kc.path_of(sub), exist_ok=True)
    if what == "nodes":
        node_memory(args[0], args[1], args[2], args[3] == "1", int(args[4]), int(args[5]))
        return
    if what == "pick":
        pick(args[0], args[1] == "true")
        return
    if what == "probe":
        probe(args[0], args[1], args[2], args[3] == "true")
        return
    if what == "stats-nodes":
        stats_nodes(args[0], int(args[1]))
        return
    namespaces = [x for x in sys.stdin.read().split() if x]
    if what == "claims":
        section_c(namespaces, args[0])
    else:
        section_d(namespaces, args[0])


main()
TP_NS_PY
  TP_NS_FILE="$TP_RD_DIR/tp-ns"
  export TP_CLI TP_CACHE_DIR="$TP_RD_DIR/cache" TP_KC_FILE="$TP_RD_DIR/tp-kc" TP_READ_TIMEOUT
  # The questions asked once per namespace are answered without starting
  # python when the type is already read.
  tp_dir_of() {
    case "$1" in
      pods|pod) echo pods ;;
      pvc|persistentvolumeclaims) echo persistentvolumeclaims ;;
      deploy|deployments) echo deployments.apps ;;
      sts|statefulsets) echo statefulsets.apps ;;
      ds|daemonsets) echo daemonsets.apps ;;
      cronjob|cronjobs) echo cronjobs.batch ;;
      job|jobs) echo jobs.batch ;;
      *) return 1 ;;
    esac
  }
  tp_k() {
    if [ $# -eq 6 ] && [ "$1" = get ] && [ "$3" = -n ] && [ "$5" = -o ] && [ "$6" = json ]; then
      _kf=""; _kok=true; _oifs=$IFS; IFS=,
      for _kw in $2; do
        IFS=$_oifs
        _kd=$(tp_dir_of "$_kw") && [ -f "$TP_CACHE_DIR/lists/$_kd/ok" ] || { _kok=false; break; }
        [ -f "$TP_CACHE_DIR/lists/$_kd/ns/$4.json" ] && _kf="$_kf $TP_CACHE_DIR/lists/$_kd/ns/$4.json"
      done
      IFS=$_oifs
      if $_kok; then
        printf '{"apiVersion": "v1", "kind": "List", "items": [\n'
        # shellcheck disable=SC2086
        [ -z "$_kf" ] || awk 'FNR == 1 || $0 == "]}" { next } { sub(/,$/, ""); if (n++) printf ",\n"; printf "%s", $0 }' $_kf
        printf '\n]}\n'
        return 0
      fi
    fi
    python3 -I "$TP_KC_FILE" "$@"
  }
  K=tp_k
fi

# ── THE ARRAY'S MANAGEMENT ADDRESS NEVER LEAVES ─────────────────────────────
# One last pass over every file, after they are all written: each management
# address becomes array-1, array-2 ... wherever it appears, error messages and
# event text included. The addresses come from the backend objects, the
# environment and the files themselves.
TP_ALIAS_PY='
import io, json, os, re, sys
n = int(sys.argv[1])
sources, files = sys.argv[2:2 + n], [f for f in sys.argv[2 + n:] if os.path.isfile(f)]
found = set()
def add(value):
    v = str(value or "").strip().strip("\"\x27,")
    v = re.sub(r"^[a-z]+://", "", v).split("/")[0].split("@")[-1]
    if v.startswith("["):
        v = v[1:].split("]")[0]
    elif v.count(":") == 1:
        v = v.split(":")[0]
    if len(v) > 3 and re.match(r"^[A-Za-z0-9._:-]+$", v) and not v.startswith(("<", "array-")) and v.lower() not in ("unknown", "none", "null"):
        found.add(v)
def walk(node):
    if isinstance(node, dict):
        for k, v in node.items():
            if k in ("managementLIF", "management_lif") and isinstance(v, str):
                add(v)
            else:
                walk(v)
    elif isinstance(node, list):
        for v in node:
            walk(v)
for v in (os.environ.get("ONTAP_MGMT_LIF"), os.environ.get("ONTAP_API_BASE")):
    add(v)
for path in sources:
    try:
        walk(json.load(open(path)))
    except (IOError, OSError, ValueError):
        pass
texts = {}
for path in files:
    with io.open(path, "r", encoding="utf-8", errors="surrogateescape") as fh:
        texts[path] = fh.read()
    for pattern in (r"\bmgmt=(\S+)", r"\"(?:managementLIF|management_lif)\": *\"([^\"]+)\"",
                    r"https?://([^/\s\"\x27]+)/(?:api/(?:storage|svm|cluster|network|protocols|snapmirror)|servlets/)"):
        for hit in re.findall(pattern, texts[path]):
            add(hit)
ordered = sorted(found)
alias = dict((v, "array-%d" % (i + 1)) for i, v in enumerate(ordered))
for path, text in texts.items():
    for v in sorted(ordered, key=len, reverse=True):
        # An address is also part of names (ontapnas_<address>, the default name
        # of a backend): only another digit makes it a different address.
        if re.match(r"^[0-9]+(?:\.[0-9]+){3}$", v):
            before, after = r"(?<![0-9])(?<![0-9]\.)", r"(?![0-9])(?!\.[0-9])"
        else:
            before, after = r"(?<![A-Za-z0-9-])(?<![A-Za-z0-9]\.)", r"(?![A-Za-z0-9-])(?!\.[A-Za-z0-9])"
        text = re.sub(before + re.escape(v) + after, alias[v], text, flags=re.I)
    with io.open(path, "w", encoding="utf-8", errors="surrogateescape") as fh:
        fh.write(text)
'
tp_alias_array() {
  command -v python3 >/dev/null 2>&1 || return 0
  _ad="${TP_RD:-/tmp}/tp-alias.$TP_RUN"; mkdir -p "$_ad" 2>/dev/null || return 0
  $K get tridentbackendconfigs.trident.netapp.io -A -o json >"$_ad/1" 2>/dev/null
  $K get tbc -n trident -o json >"$_ad/2" 2>/dev/null
  $K get tridentbackends -n trident -o json >"$_ad/3" 2>/dev/null
  _af=""
  for f in "$@"; do case "$f" in *.xlsx|*.tgz) ;; *) [ -f "$f" ] && _af="$_af $f" ;; esac; done
  # shellcheck disable=SC2086
  python3 -c "$TP_ALIAS_PY" 3 "$_ad/1" "$_ad/2" "$_ad/3" $_af \
    || TP_ALIAS_FAILED=1
  rm -rf "$_ad"
}

# ── NEVER THE RAW ANSWER ────────────────────────────────────────────────────
# tp_only <what>: reads JSON on stdin and prints only the fields named here for
# <what>. A backend configuration or an Application carries credentials, so an
# answer is never copied to the report: not when jq is missing, not when the
# answer is not the JSON expected.
TP_ONLY_PY='
import json, sys
what = sys.argv[1]
def d(x): return x if isinstance(x, dict) else {}
def t(x, alt="-"): return x if isinstance(x, (str, int, float)) and not isinstance(x, bool) and x != "" else alt
try:
    doc = json.load(sys.stdin)
    if not isinstance(doc, dict):
        raise ValueError
    items = doc.get("items") if what in ("tridentctl", "argo") else doc.get("records")
    if what == "tridentctl":
        for b in items:
            c = d(b.get("config"))
            print("   %s\t%s\tsvm=%s\tmgmt=%s\tdata=%s\tprefix=%s" % (t(b.get("name")),
                  t(c.get("storageDriverName"), t(b.get("storageDriverName"))), t(c.get("svm")),
                  t(c.get("managementLIF")), t(c.get("dataLIF")), t(c.get("storagePrefix"))))
    elif what == "argo":
        for a in items:
            m, s = d(a.get("metadata")), d(a.get("spec"))
            p = d(s.get("syncPolicy"))
            auto = p.get("automated")
            print("   %s/%s  dest=%s  sync=%s" % (t(m.get("namespace")), t(m.get("name")),
                  t(d(s.get("destination")).get("namespace")),
                  "manual" if auto is None else "automated prune=%s selfHeal=%s" % (
                      str(d(auto).get("prune") is True).lower(), str(d(auto).get("selfHeal") is True).lower())))
    elif what == "cluster":
        print("   %s   %s" % (t(doc.get("name"), "?"), t(d(doc.get("version")).get("full"), "?")))
    elif what == "aggregates":
        for r in items:
            b = d(d(r.get("space")).get("block_storage"))
            print("   %s  free=%d GiB  of %d GiB" % (t(r.get("name")), int(t(b.get("available"), 0)) // 1073741824,
                  int(t(b.get("size"), 0)) // 1073741824))
    elif what == "svms":
        for r in items:
            print("   %s  %s  nfs=%s  iscsi=%s" % (t(r.get("name")), t(r.get("state")),
                  str(bool(d(r.get("nfs")).get("enabled"))).lower(), str(bool(d(r.get("iscsi")).get("enabled"))).lower()))
    elif what == "license":
        print("present" if t(doc.get("num_records"), 0) else "ABSENT")
    elif what == "peers":
        if not items:
            print("   none — SnapMirror needs a peer relationship first")
        for r in items:
            print("   %s -> %s  %s" % (t(d(r.get("svm")).get("name")), t(d(d(r.get("peer")).get("svm")).get("name")), t(r.get("state"))))
except Exception:
    print("   unknown: the answer could not be parsed, and it is not shown.")
    sys.exit(1)
'
tp_only() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -c "$TP_ONLY_PY" "$1"
  else
    cat >/dev/null
    echo "   unknown: python3 is needed to show these fields, and the raw answer is never shown."
  fi
}

# ── WHO OWNS A WORKLOAD ─────────────────────────────────────────────────────
#
# THE SAME QUESTION THE ENGINE ASKS, ASKED THE SAME WAY.
#
# This used to walk `ownerReferences` over `deploy,sts` and stop there, which
# is HALF of the product's method and the weaker half. Seen: a
# `postgresql` resource existed, with its
# claim, and the report said the namespace had no operator — because Zalando's
# postgres-operator sets no ownerReference at all (`enable_owner_references`
# is off by default, and the StatefulSet it manages reads `SIN OWNER`).
#
# Two lines below that, the report says "Scaling what an operator owns
# achieves nothing — it reconciles the replicas back in seconds". So the
# warning was printed for the operators that did not need it and withheld
# from the one that did: the window gets planned as a plain scale to zero, the
# StatefulSet is scaled, and the operator puts the replicas back mid-cutover.
#
# The product answers this in two steps, and so does this:
#
#   1. an ownerReference whose kind is not one of Kubernetes's own; failing
#      that,
#   2. the conventions the registry records — EVERY required label must match,
#      the named label carries the CR's name, and THE CR IS CONFIRMED TO
#      EXIST before the claim is made.
#
# Step 2's confirmation is the whole reason this is not "match a CR with the
# same name". A bare `StatefulSet/db` can carry no owner and
# no CR, and matching on name alone would turn every hand-made StatefulSet
# into an operated one the moment something in the namespace shares its name.
# A label convention is evidence about somebody else's cluster; it is checked
# before it is acted on.
#
# DaemonSets are read too. One holds a claim in a test namespace, and a
# `get deploy,sts` never saw it.

#   Kinds with a tested stop recipe. Generated from the product's
#   operator catalogue; a test fails if the two drift. Embedded rather than
#   imported because this script is one file copied to a jumphost with
#   nothing installed.
#   "RedisFailover" REMOVED: spotahome/redis-operator
#   confirmed archived upstream, no
#   successor named -- gone from the catalogue, so it is gone here
#   too, per this list's own generation rule above.
TP_KNOWN_OPERATORS="Alertmanager|CassandraDatacenter|ClickHouseInstallation|Cluster|CrdbCluster|Dragonfly|Elasticsearch|EtcdCluster|KafkaNodePool|MariaDB|MongoDBCommunity|MysqlCluster|OpenSearchCluster|PerconaServerMongoDB|PerconaXtraDBCluster|PostgresCluster|Prometheus|RabbitmqCluster|RedisCluster|Seaweed|TemporalCluster|Tenant|VMCluster|ZookeeperCluster|kafka|postgresql"

#   Operators that MANAGE a workload without OWNING it, so no ownerReference
#   points at them. One WHITESPACE-SEPARATED word per kind:
#       CR kind|resource to confirm it with|label carrying its name|labels that must all match
#   Generated from the product's operator registry; a test fails if the two
#   drift. Same reason as
#   above: nothing is installed on a jumphost.
TP_OWNERSHIP_CONVENTIONS="postgresql|postgresqls|cluster-name|application=spilo"

#   The product's rule for "this custom resource is OpenShift's Cluster
#   Monitoring Operator's" (the product's evidence function: the group, the kinds, and
#   ANY of the namespace, the managed-by label or an ownerReference to the
#   operator). The plan uses that function; the assessment reads the same rule
#   from here, so the two name the same operator for the same claim. Generated
#   from the product's rule; a test fails if the two drift or answer differently.
TP_CMO_RULE="kinds=Prometheus,Alertmanager,ThanosRuler;group=monitoring.coreos.com;namespaces=openshift-monitoring,openshift-user-workload-monitoring;manager=cluster-monitoring-operator;label=app.kubernetes.io/managed-by=cluster-monitoring-operator"

#   Namespaces the product treats as the platform's own, apart from `openshift-*`
#   and `kube-*` (which are matched by prefix). Same list as the product's
#   the product's own system-namespace list; a test fails if the two drift.
TP_PLATFORM_NAMESPACES="kube-system|kube-public|kube-node-lease|trident|longhorn-system|mariadb-operator|trident-protect"

#   DATA ENGINES RECOGNISED, AND WHAT A COPY OF THE VOLUME MISSES.
#
#   WHY THIS IS IN A PRE-ASSESSMENT AT ALL.
#   a Redis started with `--save "" --appendonly no` — a legitimate and common
#   configuration — held 5000 keys in memory and ZERO files on its volume.
#   `tp auto` copied it, validated it, cut it over, reported
#   `copied 1 · validated 1 · cut over 1`, exited 0 and called the two trees
#   identical. They were. Afterwards `DBSIZE` returned 0. The copy was
#   faithful to nothing and reported as a success, and no check could
#   ever have caught it: every one of them compares the source with the
#   destination, and both were empty.
#
#   The place that question had to be asked is here, BEFORE anything moves.
#
#   The sentence in the last field is what NetApp's own published execution
#   hook does to that engine before a snapshot (github.com/NetApp/Verda), and
#   it is the best short statement there is of what each engine keeps
#   somewhere other than the volume. Kafka's is the interesting one: NetApp
#   publishes NO hook for it, having tested that a crash-consistent copy
#   restores — so the absence is a finding too, and not an omission.
#
#   One row per engine, fields separated by SEMICOLONS so that the image
#   pattern can use `|` and the kind list can use `,`:
#       name;image regex;custom resource kinds;memory-first?;what the hook does
TP_DATA_ENGINES="
Artifactory;artifactory;OpenshiftArtifactoryHa;on-disk;NOTHING - the binaries are on the volume, but the metadata is in the database, which is outside the volume unless it is Derby
PostgreSQL;postgres|spilo|timescale|citus;postgresql,PostgreSQL,Postgresql,PostgresCluster,Cluster;on-disk;LOCKs every table and calls pg_backup_start() before the snapshot
MySQL;mysql|percona-xtradb;MysqlCluster,MySQLCluster,InnoDBCluster,PerconaXtraDBCluster;on-disk;runs FLUSH TABLES WITH READ LOCK and holds the database read-only across it
MariaDB;mariadb;MariaDB;on-disk;flushes and read-locks, and NetApp warn that non-InnoDB tables are not even crash-consistent without it
MongoDB;mongo;MongoDB,MongoDBCommunity,PerconaServerMongoDB;on-disk;calls db.fsyncLock() to push pending writes onto the volume and block new ones
Cassandra;cassandra|scylla;CassandraDatacenter,ScyllaCluster;on-disk;runs nodetool flush: until it does the memtables are in memory and only the commitlog is on disk
Elasticsearch;elasticsearch|opensearch;Elasticsearch,Elasticsearch.logging.openshift.io,OpenSearchCluster;on-disk;flushes every index and sets index.blocks.read_only for the duration
Kafka;kafka;kafka,KafkaNodePool;on-disk;NOTHING - NetApp tested that Kafka restores from a crash-consistent copy and publish no hook for it
Redis;redis|valkey|dragonfly|keydb;RedisCluster,RedisEnterpriseCluster,Valkey,Dragonfly;memory-first;runs BGSAVE, because until it does the keyspace is in memory and the volume may hold nothing at all
SQL Server;mssql|sqlserver|sql-server;;on-disk;puts every database into READ_ONLY for the duration of the snapshot
YugabyteDB;yugabyte|yb-master|yb-tserver;;on-disk;takes YugabyteDB's OWN snapshot with yb-admin - the volume alone is not the unit of recovery
"

#   An image whose name matches an engine above and that is NOT the engine.
#   Every one of these was going to be reported as a database: `postgres` is
#   in `postgres-operator` and in `postgres-exporter`, and the operator's own
#   pod holds no data at all. Over-matching here would fill the section with
#   controllers and metrics sidecars and bury the one line that matters.
TP_NOT_THE_ENGINE="exporter|metrics|operator|controller|backup|restore|dump|bouncer|proxy|haproxy|maxscale|orchestrator|-cli|kubectl|busybox|debug"

#   The kinds the product can stop through a custom resource, in every
#   spelling it accepts, plus the two kinds it handles
#   outside the registry (Strimzi's Kafka, KubeVirt's VirtualMachine).
TP_REGISTRY_OPERATORS="ActiveMQArtemis|Alertmanager|CassandraDatacenter|Central|ClickHouseInstallation|ClickHouseKeeperInstallation|Cluster|CouchbaseCluster|CrdbCluster|DevWorkspace|Dragonfly|Elasticsearch|Elasticsearch.logging.openshift.io|EtcdCluster|EtcdCluster.etcd.aenix.io|Hazelcast|InnoDBCluster|Kafka|KafkaNodePool|Keycloak|MariaDB|Milvus|MongoDB|MongoDBCommunity|MySQLCluster|MysqlCluster|NexusRepo|OpenSearchCluster|OpenshiftArtifactoryHa|PerconaServerMongoDB|PerconaXtraDBCluster|PostgreSQL|PostgresCluster|Postgresql|Prometheus|RabbitmqCluster|RedisCluster|RedisEnterpriseCluster|ScyllaCluster|Seaweed|SolrCloud|TemporalCluster|Tenant|ThanosRuler|TidbCluster|VMCluster|Valkey|VirtualMachine|ZookeeperCluster|activemqartemis|alertmanager|cassandradatacenter|central|clickhouseinstallation|clickhousekeeperinstallation|cluster|couchbasecluster|crdbcluster|devworkspace|dragonfly|elasticsearch|elasticsearch.logging.openshift.io|etcdcluster|etcdcluster.etcd.aenix.io|hazelcast|innodbcluster|kafka|kafkanodepool|keycloak|mariadb|milvus|mongodb|mongodbcommunity|mysqlcluster|nexusrepo|opensearchcluster|openshiftartifactoryha|perconaservermongodb|perconaxtradbcluster|postgrescluster|postgresql|prometheus|rabbitmqcluster|rediscluster|redisenterprisecluster|scyllacluster|seaweed|solrcloud|temporalcluster|tenant|thanosruler|tidbcluster|valkey|virtualmachine|vmcluster|zookeepercluster"

#   Of those, the ones whose CRD declares a minimum ABOVE ZERO. Patching the
#   custom resource to zero is refused by the API server, so there is no stop
#   through the custom resource at all: the operator has to be held down and
#   the workload scaled underneath it.
#
#   THIS IS THE ONE THE REPORT NEVER SAID. The inventory named the operators
#   and stopped there, and "there is an operator here" and "it can be stopped"
#   are different sentences. A namespace whose operator refuses zero is a
#   namespace that may be copied HOT — and everything the engines above need
#   before a copy is worth anything applies to exactly those.
#
#   Generated from the product's registry; the drift test fails in
#   both directions, because a kind missing here is a hot copy nobody warned
#   about and a kind invented here is a window asked for and not needed.
TP_REFUSES_ZERO="Cluster|CouchbaseCluster|CrdbCluster|InnoDBCluster|KafkaNodePool|MongoDBCommunity|MySQLCluster|OpenshiftArtifactoryHa|PostgresCluster|Seaweed|TemporalCluster|Tenant|ZookeeperCluster|cluster|couchbasecluster|crdbcluster|innodbcluster|kafkanodepool|mongodbcommunity|openshiftartifactoryha|postgrescluster|seaweed|temporalcluster|tenant|zookeepercluster"

#   The CRDs section G2 looks for, as Kind=resource pairs: one per entry of
#   the product's operator registry, plus Strimzi's Kafka, which
#   it handles outside the registry. A resource with a dot is
#   plural.group and is matched on both; one without is matched on kind alone.
#   Generated, not typed: a test fails on drift.
TP_REGISTRY_CRDS="ActiveMQArtemis=activemqartemises.broker.amq.io;Alertmanager=alertmanagers.monitoring.coreos.com;CassandraDatacenter=cassandradatacenters.cassandra.datastax.com;Central=centrals.platform.stackrox.io;ClickHouseInstallation=clickhouseinstallations.clickhouse.altinity.com;ClickHouseKeeperInstallation=clickhousekeeperinstallations.clickhouse-keeper.altinity.com;Cluster=clusters.postgresql.cnpg.io;CouchbaseCluster=couchbaseclusters.couchbase.com;CrdbCluster=crdbcluster;DevWorkspace=devworkspaces.workspace.devfile.io;Dragonfly=dragonflies.dragonflydb.io;Elasticsearch=elasticsearches.elasticsearch.k8s.elastic.co;Elasticsearch.logging.openshift.io=elasticsearches.logging.openshift.io;EtcdCluster=etcdclusters.etcd-operator.cozystack.io;EtcdCluster.etcd.aenix.io=etcdclusters.etcd.aenix.io;Hazelcast=hazelcasts.hazelcast.com;InnoDBCluster=innodbclusters.mysql.oracle.com;KafkaNodePool=kafkanodepool;Keycloak=keycloaks.k8s.keycloak.org;MariaDB=mariadb;Milvus=milvuses.milvus.io;MongoDB=mongodb.mongodb.com;MongoDBCommunity=mongodbcommunity;MySQLCluster=mysqlclusters.moco.cybozu.com;MysqlCluster=mysqlclusters.mysql.presslabs.org;NexusRepo=nexusrepos.sonatype.com;OpenSearchCluster=opensearchclusters.opensearch.org;OpenshiftArtifactoryHa=openshiftartifactoryhas.charts.helm.k8s.io;PerconaServerMongoDB=perconaservermongodbs.psmdb.percona.com;PerconaXtraDBCluster=perconaxtradbclusters.pxc.percona.com;PostgresCluster=postgresclusters.postgres-operator.crunchydata.com;Prometheus=prometheuses.monitoring.coreos.com;RabbitmqCluster=rabbitmqclusters.rabbitmq.com;RedisCluster=redisclusters.redis.redis.opstreelabs.in;RedisEnterpriseCluster=redisenterpriseclusters.app.redislabs.com;ScyllaCluster=scyllaclusters.scylla.scylladb.com;Seaweed=seaweeds.seaweed.seaweedfs.com;SolrCloud=solrclouds.solr.apache.org;TemporalCluster=temporalclusters.temporal.io;Tenant=tenants.minio.min.io;ThanosRuler=thanosrulers.monitoring.coreos.com;TidbCluster=tidbclusters.pingcap.com;VMCluster=vmclusters.operator.victoriametrics.com;Valkey=valkeys.hyperspike.io;VirtualMachine=virtualmachines.kubevirt.io;ZookeeperCluster=zookeeperclusters.zookeeper.pravega.io;postgresql=postgresql;Kafka=kafkas.kafka.strimzi.io"

# The field of each operator resource that sets the StorageClass of its claims.
# Generated from storage_class_path of the product's operator registry: a test
# fails on drift.
TP_SC_FIELDS='{"ActiveMQArtemis":[[null,"spec.deploymentPlan.storage.storageClassName"]],"Alertmanager":[[null,"spec.storage.volumeClaimTemplate.spec.storageClassName"]],"Central":[[null,"spec.central.db.persistence.persistentVolumeClaim.storageClassName"]],"ClickHouseInstallation":[[null,"spec.templates.volumeClaimTemplates[*].spec.storageClassName"]],"ClickHouseKeeperInstallation":[[null,"spec.templates.volumeClaimTemplates[*].spec.storageClassName"]],"Cluster":[["^{name}-\\d+$","spec.storage.storageClass"],["^{name}-\\d+-wal$","spec.walStorage.storageClass"]],"Elasticsearch":[[null,"spec.nodeSets[*].volumeClaimTemplates[*].spec.storageClassName"]],"KafkaNodePool":[["^data-\\d+-.+-{name}-\\d+$","spec.storage.volumes[*].class"],["^data-.+-{name}-\\d+$","spec.storage.class"]],"Prometheus":[[null,"spec.storage.volumeClaimTemplate.spec.storageClassName"]],"RabbitmqCluster":[[null,"spec.persistence.storageClassName"]],"ThanosRuler":[[null,"spec.storage.volumeClaimTemplate.spec.storageClassName"]]}'

# Operators that leave their claims without an ownerReference and name
# themselves in the claim's labels. Generated from claim_owner of the product's
# operator registry: a test fails on drift.
TP_CLAIM_CONVENTIONS="KafkaNodePool|kafkanodepools.kafka.strimzi.io|strimzi.io/pool-name|strimzi.io/kind=Kafka Kafka|kafkas.kafka.strimzi.io|strimzi.io/cluster|strimzi.io/kind=Kafka"

# tp_stop_strategy <kind> <how-many-other-namespaces-hold-this-kind>
#
# The same four answers the product's engine gives, in the same
# order, from the same evidence:
#
#   plain             an ordinary workload: it scales to zero and stays there
#   via-cr            its custom resource takes it down when patched to zero
#   hold-operator     the CR will not go to zero, so the controller has to be
#                     held down and the workload scaled underneath it
#   needs-agreement   the same, AND that controller serves other namespaces,
#                     so holding it down suspends reconciliation there too —
#                     which is not the script's to decide
#
# A test runs this and the engine's own function over every kind the registry
# knows and fails on the first disagreement.
tp_stop_strategy() {
  _kind=${1:-}; _others=${2:-0}
  case "$_kind" in
    ""|StatefulSet|Deployment|DaemonSet) echo plain; return 0 ;;
  esac
  if echo "$_kind" | grep -qE "^($TP_REFUSES_ZERO)$"; then
    :
  elif echo "$_kind" | grep -qE "^($TP_REGISTRY_OPERATORS)$"; then
    # In the registry and its CRD accepts zero: one patch and the operator
    # takes its own pods down.
    echo via-cr; return 0
  fi
  # Either the CRD refuses zero, or nobody has studied this kind. Both end at
  # the same place — scale the workload and hold the controller off it — and
  # the two are told apart in the line the report prints, not here.
  if [ "${_others:-0}" -gt 0 ] 2>/dev/null; then
    echo needs-agreement; return 0
  fi
  echo hold-operator
}

#   Itself. The Trident Port operator owns the product's own Deployment through a
#   TridentPort CR, so a run in a cluster where the product is already installed
#   listed itself as an unknown operator to go and validate. Excluded by KIND AND
#   API GROUP, not by namespace or name: it can be installed anywhere,
#   and a customer resource of their own called `trident-port` in some other
#   group is a real finding that must still be reported.
TP_OUR_OWN_KIND="TridentPort"
TP_OUR_OWN_GROUP="trident-port.netapp.io"

#   An ownerReference to one of these says the workload belongs to Kubernetes
#   itself. Kept as one jq definition used by both passes below, because two
#   copies of this list is how the two passes come to disagree.
TP_JQ_OWNERS='def tp_operator_refs: (.metadata.ownerReferences // [])[]
  | select(.kind != "ReplicaSet" and .kind != "Deployment"
           and .kind != "StatefulSet" and .kind != "DaemonSet"
           and .kind != "Job" and .kind != "CronJob" and .kind != "Node");
  def tp_holds_claim: ((.spec.volumeClaimTemplates // []) | length > 0)
    or ([(.spec.template.spec.volumes // [])[] | select(.persistentVolumeClaim)] | length > 0);'

# tp_operator_owners <namespace> [workloads-json-file] [unclaimed]
# Prints one line per operator found:  <kind>\t<name>\t<how>
# `how` is `owns it`, `manages it by label; no ownerReference`, or `ours`.
#
# ONLY OPERATORS THAT REACH A CLAIM. An owner is reported when the workload it
# owns holds a PersistentVolumeClaim (a volume of the pod template, or a
# volumeClaimTemplate). Every owned workload in a namespace that has claims
# used to be reported, so an operator's own Deployment put its owner (a
# ClusterVersion, a ClusterServiceVersion) in the list as if it were an
# application to stop, and then under "WHERE THE COPY WOULD BE HOT". Stopping
# such an owner stops nothing that holds data. The third argument `unclaimed`
# asks the opposite question, so the report can say what it left out.
tp_operator_owners() {
  _ns=$1; _wfile=${2:-}; _want=true
  [ "${3:-}" = "unclaimed" ] && _want=false
  $HAVE_JQ || return 0
  _owhy="$TP_RD/tp-owners.$TP_RUN.$_ns"; rm -f "$_owhy"
  if [ -n "$_wfile" ] && [ -s "$_wfile" ]; then
    _wjson=$(cat "$_wfile")
  else
    TP_RD_QUIET=1 tp_read "the workloads of namespace $_ns" "$TP_RD/tp-ow.$TP_RUN" $K get deploy,sts,ds -n "$_ns" -o json
    _wjson=$(cat "$TP_RD/tp-ow.$TP_RUN" 2>/dev/null)
    rm -f "$TP_RD/tp-ow.$TP_RUN"
  fi
  if [ -z "$_wjson" ]; then
    # No document at all: the answer is "unknown", and never "no operator".
    if [ -z "$_wfile" ] || [ ! -s "$_wfile" ]; then
      _w=$(tail -n 1 "$TP_UNREAD_LOG" 2>/dev/null | cut -f2)
      echo "the workload list could not be read (${_w:-no answer})" > "$_owhy"
    else
      echo "the workload list could not be read" > "$_owhy"
    fi
    return 0
  fi

  _jerr="$TP_RD/tp-jerr.$TP_RUN"
  _ownrows=$(printf '%s' "$_wjson" | jq -r "$TP_JQ_OWNERS"'
    .items[]? | select(tp_holds_claim == $want) | tp_operator_refs
    | . as $r
    | "\($r.kind)\t\($r.name)\t"
      + (if $r.kind == $ourkind
            and (($r.apiVersion // "") | split("/") | .[0]) == $ourgroup
         then "ours" else "owns it" end)' \
    --arg ourkind "$TP_OUR_OWN_KIND" --arg ourgroup "$TP_OUR_OWN_GROUP" \
    --argjson want "$_want" 2>"$_jerr"); _jrc=$?
  if [ "$_jrc" -ne 0 ]; then
    _y=$(tp_why_of "$_jerr" "$_jrc")
    echo "jq could not read the workload list ($_y)" > "$_owhy"
    tp_note_unread "the operators of namespace $_ns" "jq failed: $_y"
    rm -f "$_jerr"
    return 0
  fi
  rm -f "$_jerr"
  [ -n "$_ownrows" ] && printf '%s\n' "$_ownrows" | sort -u

  # PODS WHOSE CONTROLLER IS A CUSTOM RESOURCE. Some operators run their pods
  # through a resource of their own (a pod set) that is neither a Deployment
  # nor a StatefulSet, so the pass above never sees it, and the namespace was
  # called operator-free. Each such pod that holds a claim is followed up its
  # ownerReferences, through custom resources only, to the last owner that can
  # be read, which is the resource the user wrote. Only for claim holders.
  if [ "$_want" = true ]; then
    if TP_RD_QUIET=1 tp_read "the pods of namespace $_ns" "$TP_RD/tp-op.$TP_RUN" $K get pods -n "$_ns" -o json; then
      _pjson=$(cat "$TP_RD/tp-op.$TP_RUN" 2>/dev/null)
    else
      _pjson=""
      echo "the pod list could not be read ($(tail -n 1 "$TP_UNREAD_LOG" 2>/dev/null | cut -f2))" >> "$_owhy"
    fi
    rm -f "$TP_RD/tp-op.$TP_RUN"
    if [ -n "$_pjson" ]; then
      printf '%s' "$_pjson" | jq -r "$TP_JQ_OWNERS"'
        .items[]? | select([(.spec.volumes // [])[] | select(.persistentVolumeClaim)] | length > 0)
        | tp_operator_refs | "\(.apiVersion)\t\(.kind)\t\(.name)"' 2>/dev/null | sort -u \
      | while IFS=$'\t' read -r _av _ok _on; do
          [ -n "$_ok" ] || continue
          _hops=0
          while [ "$_hops" -lt 4 ]; do
            _grp=${_av%%/*}; [ "$_grp" = "$_av" ] && _grp=""
            TP_RD_QUIET=1 tp_read "the custom resource $_ok/$_on of namespace $_ns" "$TP_RD/tp-up.$TP_RUN" $K get "$_ok.$_grp" "$_on" -n "$_ns" -o json
            if [ $? -eq 1 ]; then
              echo "the owner of $_ok/$_on could not be followed ($(tail -n 1 "$TP_UNREAD_LOG" 2>/dev/null | cut -f2))" >> "$_owhy"
            fi
            _up=$(jq -r "$TP_JQ_OWNERS"'
              ([(.items[]? // .) | tp_operator_refs] | first) // empty
              | "\(.apiVersion)\t\(.kind)\t\(.name)"' < "$TP_RD/tp-up.$TP_RUN" 2>/dev/null)
            rm -f "$TP_RD/tp-up.$TP_RUN"
            [ -n "$_up" ] || break
            IFS=$'\t' read -r _av _ok _on <<TP_UP
$_up
TP_UP
            _hops=$((_hops + 1))
          done
          _how="owns it"
          [ "$_ok" = "$TP_OUR_OWN_KIND" ] && [ "${_av%%/*}" = "$TP_OUR_OWN_GROUP" ] && _how="ours"
          printf '%s\t%s\t%s\n' "$_ok" "$_on" "$_how"
        done | sort -u
    fi
  fi

  while IFS='|' read -r _kind _res _label _req; do
    [ -n "$_kind" ] || continue
    # Only workloads that no operator owns: one that already has an owner was
    # answered by the pass above, and answering it twice by a weaker method
    # is how the two answers come to disagree.
    _cands=$(printf '%s' "$_wjson" | jq -r "$TP_JQ_OWNERS"'
      .items[]? | select(tp_holds_claim == $want)
      | select([tp_operator_refs] | length == 0)
      | (.metadata.labels // {}) as $l
      | select([$req | split(",")[] | select(length > 0) | split("=")
                | $l[.[0]] == .[1]] | all)
      | ($l[$namelabel] // "") | select(. != "")' \
      --arg namelabel "$_label" --arg req "$_req" --argjson want "$_want" \
      2>/dev/null | sort -u)
    for _name in $_cands; do
      # The confirmation. Without it a copied label stops an application
      # through a custom resource that is not there.
      TP_RD_QUIET=1 tp_read "the custom resource $_res/$_name of namespace $_ns" "$TP_RD/tp-cr.$TP_RUN" $K get "$_res" "$_name" -n "$_ns"
      case $? in
        0) printf '%s\t%s\t%s\n' "$_kind" "$_name" \
             "manages it by label; no ownerReference" ;;
        1) echo "the custom resource $_res/$_name could not be confirmed ($(tail -n 1 "$TP_UNREAD_LOG" 2>/dev/null | cut -f2))" >> "$_owhy" ;;
      esac
      rm -f "$TP_RD/tp-cr.$TP_RUN"
    done
  done <<TP_CONVENTIONS
$(printf '%s\n' $TP_OWNERSHIP_CONVENTIONS)
TP_CONVENTIONS
  # Explicitly, because otherwise the exit status is whatever the last CR
  # confirmation happened to return: "no operator here" would read as a
  # failure to a caller that checks, and "an operator here" as a success.
  return 0
}

# tp_flux_list: every Kustomization and HelmRelease with what it applies and
# from which source object. Names and paths only.
tp_flux_list() {
  _fk=0; _fh=0
  if $HAVE_JQ; then
    tp_read "the Flux Kustomization list" "$TP_RD/tp-fk.$TP_RUN" $K get kustomizations.kustomize.toolkit.fluxcd.io -A -o json; _fk=$?
    [ $_fk -ne 0 ] || jq -r '.items[]? |
      "   Kustomization \(.metadata.namespace)/\(.metadata.name)  source=\(.spec.sourceRef.kind // "-")/\(.spec.sourceRef.name // "-")  path=\(.spec.path // "./")  suspended=\(.spec.suspend == true)"' \
      "$TP_RD/tp-fk.$TP_RUN" 2>/dev/null
    tp_read "the Flux HelmRelease list" "$TP_RD/tp-fh.$TP_RUN" $K get helmreleases.helm.toolkit.fluxcd.io -A -o json; _fh=$?
    [ $_fh -ne 0 ] || jq -r '.items[]? |
      "   HelmRelease \(.metadata.namespace)/\(.metadata.name)  chart=\(.spec.chart.spec.chart // .spec.chartRef.name // "-") \(.spec.chart.spec.version // "")  source=\(.spec.chart.spec.sourceRef.kind // .spec.chartRef.kind // "-")/\(.spec.chart.spec.sourceRef.name // .spec.chartRef.name // "-")  suspended=\(.spec.suspend == true)"' \
      "$TP_RD/tp-fh.$TP_RUN" 2>/dev/null
    rm -f "$TP_RD/tp-fk.$TP_RUN" "$TP_RD/tp-fh.$TP_RUN"
  else
    tp_show "the Flux Kustomization list" $K get kustomizations.kustomize.toolkit.fluxcd.io -A --no-headers -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name; _fk=$?
    tp_show "the Flux HelmRelease list" $K get helmreleases.helm.toolkit.fluxcd.io -A --no-headers -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name; _fh=$?
  fi
  if [ $_fk -eq 2 ] && [ $_fh -eq 2 ]; then echo "   no Flux"; fi
}

# ── ARGO CD AND ARGO WORKFLOWS: HOW THEY ARE SET UP ─────────────────────────
#
# READ-ONLY (`get` only), and it never turns an instrument that cannot see
# into a fact: a list that could not be read prints "unreadable", never 0 and
# never "none". "not installed" is said only when the API itself says the
# resource type does not exist.
#
# The product asks the same questions the same way — `applications.argoproj.io`
# fully qualified (a Trident Protect CRD also has the plural `applications`),
# `automated` PRESENT is auto-sync whatever it holds, an ApplicationSet child
# is an Application with an ownerReference of kind ApplicationSet, and a claim belongs to a Workflow by an
# argoproj.io ownerReference of kind Workflow or by the
# workflows.argoproj.io/workflow label.
#
# tp_argo_read <crd> <resource> <outfile>
#   prints ok | absent | unreadable ; on ok the JSON list is in <outfile>
tp_argo_read() {
  _crd=$1; _res=$2; _file=$3; _errf="${3}.err"
  : > "$_file"
  _crd_err=$($K get crd "$_crd" -o name 2>&1 >/dev/null); _crd_rc=$?
  if [ "$_crd_rc" -ne 0 ]; then
    case "$_crd_err" in
      *NotFound*|*"not found"*) echo absent; return 0 ;;
    esac
    # The CRD itself could not be read (no RBAC on CRDs, say). Try the list
    # before giving up: the list is what is wanted.
  fi
  if $K get "$_res" -A -o json >"$_file" 2>"$_errf"; then
    if $HAVE_JQ && jq -e '.items | type == "array"' "$_file" >/dev/null 2>&1; then
      rm -f "$_errf"; echo ok; return 0
    fi
    rm -f "$_errf"; tp_note_unread "the $_res list" "the answer was not a list"; echo unreadable; return 0
  fi
  if grep -qiE "doesn't have a resource type|the server could not find the requested resource" "$_errf" 2>/dev/null; then
    rm -f "$_errf"; echo absent; return 0
  fi
  tp_note_unread "the $_res list" "$(tp_why_of "$_errf" 1)"
  rm -f "$_errf"; echo unreadable
}

tp_argo_probe() {
  _tmp="${TP_RD:-/tmp}/tp-argo.$$"
  echo "-- Argo CD ApplicationSets and Applications (read-only) --"
  $HAVE_JQ || echo "   NOTE: jq is missing, so no list can be counted: every count below is unreadable."

  _state=$(tp_argo_read applicationsets.argoproj.io applicationsets.argoproj.io "$_tmp.appsets")
  case "$_state" in
    absent)     echo "   ApplicationSets: CRD applicationsets.argoproj.io not installed" ;;
    unreadable) echo "   ApplicationSets: unreadable (could not list applicationsets.argoproj.io)" ;;
    ok)
      echo "   ApplicationSets: CRD present, $(jq '.items | length' "$_tmp.appsets") found"
      jq -r '.items[] | "     \(.metadata.namespace)/\(.metadata.name)"' "$_tmp.appsets" 2>/dev/null
      ;;
  esac

  _state=$(tp_argo_read applications.argoproj.io applications.argoproj.io "$_tmp.apps")
  case "$_state" in
    absent)
      echo "   Applications: CRD applications.argoproj.io not installed" ;;
    unreadable)
      echo "   Applications: unreadable (could not list applications.argoproj.io)"
      echo "   Applications owned by an ApplicationSet: unreadable"
      echo "   Applications with spec.syncPolicy.automated: unreadable"
      echo "   Applications with selfHeal true: unreadable"
      echo "   Application source type: unreadable" ;;
    ok)
      jq -r '
        def srcs: if ((.spec.sources // null) | type) == "array" and ((.spec.sources | length) > 0)
                  then .spec.sources
                  elif ((.spec.source // null) | type) == "object" then [.spec.source]
                  else [] end;
        def srckind:
          srcs as $s
          | if ($s | length) == 0 then "unknown"
            elif any($s[]; type != "object") then "unknown"
            elif any($s[]; (.helm // null) != null or (.chart // null) != null) then "Helm"
            elif any($s[]; (.kustomize // null) != null) then "Kustomize"
            elif any($s[]; (.plugin // null) != null) then "unknown"
            else "directory" end;
        def policy: ((.spec.syncPolicy | objects) // {});
        def automated: (policy | has("automated")) and (policy.automated != null);
        def selfheal: ((policy.automated | objects | .selfHeal) // false) == true;
        def owned: any((.metadata.ownerReferences // [])[]?; .kind == "ApplicationSet");
        .items as $a
        | "   Applications: \($a | length) in total",
          "   Applications owned by an ApplicationSet (ownerReferences kind ApplicationSet): \([$a[] | select(owned)] | length)",
          "   Applications with spec.syncPolicy.automated: \([$a[] | select(automated)] | length)",
          "   Applications with selfHeal true: \([$a[] | select(selfheal)] | length)",
          "   Application source type: Helm \([$a[] | select(srckind == "Helm")] | length), Kustomize \([$a[] | select(srckind == "Kustomize")] | length), directory (no helm/kustomize block) \([$a[] | select(srckind == "directory")] | length), unknown \([$a[] | select(srckind == "unknown")] | length)"
      ' "$_tmp.apps" 2>/dev/null || echo "   Applications: unreadable (the list could not be parsed)"
      ;;
  esac
  echo "   (a source with no helm/kustomize block can still be auto-detected by"
  echo "    Argo CD from the repository content; that is not visible here)"

  echo
  echo "-- Argo Workflows (read-only) --"
  _state=$(tp_argo_read workflows.argoproj.io workflows.argoproj.io "$_tmp.wf")
  case "$_state" in
    absent)
      echo "   Workflows: CRD workflows.argoproj.io not installed"
      echo "   Claims owned by Workflows: not installed" ;;
    unreadable)
      echo "   Workflows: unreadable (could not list workflows.argoproj.io)"
      echo "   Claims owned by Workflows: unreadable" ;;
    ok)
      echo "   Workflows: $(jq '.items | length' "$_tmp.wf")"
      if $K get pvc -A -o json >"$_tmp.pvc" 2>/dev/null \
         && jq -e '.items | type == "array"' "$_tmp.pvc" >/dev/null 2>&1; then
        echo "   Claims owned by Workflows (argoproj.io Workflow ownerReference or workflows.argoproj.io/workflow label): $(jq '[.items[]
          | select(any((.metadata.ownerReferences // [])[]?; .kind == "Workflow" and (((.apiVersion // "") | split("/")[0]) == "argoproj.io"))
                   or (((.metadata.labels // {})["workflows.argoproj.io/workflow"] // "") != ""))] | length' "$_tmp.pvc")"
      else
        tp_note_unread "the claim list (Argo Workflows ownership)" "could not be listed or parsed"
        echo "   Claims owned by Workflows: unreadable (could not list persistentvolumeclaims)"
      fi ;;
  esac
  rm -f "$_tmp".*
  return 0
}

hr() { printf '%s\n' "════════════════════════════════════════════════════════════════"; }
sec() { echo; hr; echo "  $*"; hr; }

echo "Trident Port — pre-engagement inventory"
echo "  client   $TP_CLI        context  $CTX"
echo "  date     $(date -u +%Y-%m-%dT%H:%M:%SZ)"
$HAVE_JQ || echo "  NOTE: jq is missing. The per-claim detail and the CSV need it."

# ── which namespaces ────────────────────────────────────────────────────────
TP_NS_UNREAD=""
if [ -n "$NS_FILTER" ]; then
  NAMESPACES=$(echo "$NS_FILTER" | tr ',' ' ')
  for TP_F_NS in $NAMESPACES; do
    tp_read "the claim list of namespace $TP_F_NS" "$TP_RD/tp-ns.$TP_RUN" $K get pvc -n "$TP_F_NS" --no-headers \
      || TP_NS_UNREAD=$TP_WHY
  done
  rm -f "$TP_RD/tp-ns.$TP_RUN"
else
  if tp_read "the claim list (needed to find the namespaces)" "$TP_RD/tp-ns.$TP_RUN" $K get pvc -A --no-headers; then
    NAMESPACES=$(awk '{print $1}' "$TP_RD/tp-ns.$TP_RUN" | sort -u)
  else
    NAMESPACES=""; TP_NS_UNREAD=$TP_WHY
  fi
  rm -f "$TP_RD/tp-ns.$TP_RUN"
fi
NS_COUNT=$(echo "$NAMESPACES" | tr ' ' '\n' | grep -c . || echo 0)

# ============================================================================
sec "A. CAN THIS CLUSTER MIGRATE AT ALL"

# An inventory of an estate that is still coming up reads EXACTLY like an
# inventory of a settled one, and that is the whole danger. Run minutes
# after an estate is
# bootstrapped, the CockroachDB StatefulSet did not exist yet, and the report
# said its namespace had one operator. Re-run with everything up, it had two.
# Nothing in the first report looked incomplete.
#
# What can honestly be measured from here is how recently things were made.
# It does not prove an estate is settled — a deployment that finished an hour
# ago and is still crash-looping looks old — so it never says "settled". It
# says whether anything moved while this ran, and that is a real answer.
#
# THE CUT-OFF IS A STRING, AND ON PURPOSE. The obvious way to write this is
# `now - (.metadata.creationTimestamp | fromdateiso8601) < 600` in jq, and it
# is wrong on most machines: jq 1.6's fromdateiso8601 goes through the local
# timezone. With TZ=CEST, on a timestamp generated seconds earlier:
#
#     $ jq -n 'now - ("2026-08-19T13:11:54Z" | fromdateiso8601)'
#     -3599.07
#
# — an hour into the future. West of UTC the sign flips and nothing is ever
# recent; east of it everything is. A Kubernetes creationTimestamp is always
# RFC 3339 in UTC with a Z, so these sort lexicographically, and a plain `>`
# compares the same on every jumphost in every timezone.
echo "-- Was the estate still changing while this ran? --"
CUTOFF=$(date -u -d '10 minutes ago' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)
if $HAVE_JQ && [ -n "$CUTOFF" ]; then
  YOUNG=""; TP_YOUNG_OK=true
  if tp_read "the workload list (cluster-wide)" "$TP_RD/tp-young.$TP_RUN" $K get deploy,sts,ds -A -o json; then
    YOUNG=$(jq -r --arg cutoff "$CUTOFF" '
      .items[]?
      | select(((.metadata.creationTimestamp // "") | length) > 0)
      | select(.metadata.creationTimestamp > $cutoff)
      | "     \(.metadata.namespace)/\(.kind)/\(.metadata.name)"' "$TP_RD/tp-young.$TP_RUN" 2>/dev/null) || {
      TP_YOUNG_OK=false; tp_note_unread "the workload list (cluster-wide)" "jq could not parse it"
      echo "   unknown: the workload list could not be parsed, so recent changes were not checked."; }
  else
    TP_YOUNG_OK=false
    echo "   NOT CHECKED. Do not read this as 'nothing moved'."
  fi
  rm -f "$TP_RD/tp-young.$TP_RUN"
  if ! $TP_YOUNG_OK; then
    :
  elif [ -n "$YOUNG" ]; then
    echo "   *** WORKLOADS CREATED IN THE LAST 10 MINUTES ***"
    echo "$YOUNG" | head -12
    echo "     This inventory is a snapshot of a moving estate. Anything"
    echo "     created after this run started is simply absent from it, and"
    echo "     an absent operator is a window planned without it. Re-run once"
    echo "     nothing is still being created, and plan from that run."
  else
    echo "   nothing was created in the last 10 minutes, so the estate was not"
    echo "   visibly moving while this ran. That is the cheap half of the"
    echo "   question — ask them the other half: is anything mid-deployment,"
    echo "   scaled down for now, or waiting on a change window?"
  fi
else
  echo "   NOT CHECKED — needs jq and a date that understands '10 minutes"
  echo "   ago'. Do not read this as 'nothing moved'."
fi

echo
echo "-- Kubernetes version --"
if tp_read "the Kubernetes version" "$TP_RD/tp-ver.$TP_RUN" $K version -o json; then
  _ver=$(grep -E '"gitVersion"' "$TP_RD/tp-ver.$TP_RUN" | tail -1)
  if [ -n "$_ver" ]; then echo "$_ver"; else
    tp_note_unread "the Kubernetes version" "no gitVersion in the answer"
    echo "   unknown: the Kubernetes version could not be read (the answer carried no gitVersion)."; fi
fi
rm -f "$TP_RD/tp-ver.$TP_RUN"
echo "   1.29 is the floor for live-sync: the sidecar is a native sidecar"
echo "   (initContainer with restartPolicy: Always), absent below it."

echo
echo "-- Trident --"
# THREE DIFFERENT ANSWERS, and this section used to be able to give one. It
# asked for Deployments in the namespace `trident` and nowhere else, so an
# operator installed from OperatorHub into `openshift-operators` printed
# nothing at all, and a list that could not be read was reported as "NOT
# INSTALLED". The operator and the orchestrator it runs are two different
# things: the operator alone provisions nothing, and the destination exists
# only once a TridentOrchestrator has made the controller and a backend has
# been added to it. So:
#   nothing found                        -> NOT INSTALLED
#   operator, no orchestrator            -> OPERATOR INSTALLED, NOTHING DEPLOYED FROM IT
#   an orchestrator or a controller      -> TRIDENT IS INSTALLED
#   a list that could not be read        -> unknown, never "not installed"
# Every read is a plain `get`, in every namespace.
TP_T_ERR=$(mktemp 2>/dev/null || echo /dev/null)
TP_T_DEPLOYS=$($K get deploy -A --no-headers -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,IMAGE:.spec.template.spec.containers[0].image 2>"$TP_T_ERR"); TP_T_RC=$?
# Why a read failed, in one line, from what kubectl itself said.
tp_t_why() { tail -n 1 "$TP_T_ERR" 2>/dev/null | cut -c1-160; }
TP_T_DEPLOYS_WHY=""; [ "$TP_T_RC" -ne 0 ] && TP_T_DEPLOYS_WHY=$(tp_t_why)
TP_T_OPERATOR=$(printf '%s\n' "$TP_T_DEPLOYS" | awk 'index(tolower($2), "trident-operator") || index(tolower($3), "trident-operator") {print}')
TP_T_CONTROLLER=$(printf '%s\n' "$TP_T_DEPLOYS" | awk '$2 == "trident-controller" {print}')
# The CRD read has three outcomes: found, NotFound (it is not there), or failed
# for another reason (RBAC, an unreachable API). Only the second is an absence.
TP_T_CRD=false; TP_T_CRD_UNREAD=false; TP_T_ORCH_WHY=""
if $K get crd tridentorchestrators.trident.netapp.io >/dev/null 2>"$TP_T_ERR"; then
  TP_T_CRD=true
elif ! grep -qi 'notfound\|not found' "$TP_T_ERR" 2>/dev/null; then
  TP_T_CRD_UNREAD=true; TP_T_ORCH_WHY=$(tp_t_why)
fi
TP_T_ORCH=""; TP_T_ORCH_RC=0
if $TP_T_CRD; then
  TP_T_ORCH=$($K get tridentorchestrators --no-headers -o custom-columns=NAME:.metadata.name,NAMESPACE:.spec.namespace,STATUS:.status.status 2>"$TP_T_ERR"); TP_T_ORCH_RC=$?
  [ "$TP_T_ORCH_RC" -ne 0 ] && TP_T_ORCH_WHY=$(tp_t_why)
fi
# One sentence for "could not read", with the reason when kubectl gave one.
tp_t_unread() { tp_note_unread "$3" "${2:-no reason given}"; if [ -n "$2" ]; then echo "   $1 unknown: $3 could not be read ($2)."; else echo "   $1 unknown: $3 could not be read."; fi; }
if [ -n "$TP_T_ORCH" ] || [ -n "$TP_T_CONTROLLER" ]; then
  echo "   TRIDENT IS INSTALLED"
  if [ -n "$TP_T_CONTROLLER" ]; then
    printf '%s\n' "$TP_T_CONTROLLER" | awk '{printf "   controller   %s in namespace %s   image %s\n", $2, $1, $3}'
  elif [ "$TP_T_RC" -ne 0 ]; then
    tp_t_unread "controller  " "$TP_T_DEPLOYS_WHY" "the Deployment list"
  else
    echo "   controller   none found. An orchestrator exists but no trident-controller Deployment does."
  fi
  if [ -n "$TP_T_ORCH" ]; then
    printf '%s\n' "$TP_T_ORCH" | awk '{printf "   orchestrator %s   installs into %s   status %s\n", $1, $2, $3}'
  elif $TP_T_CRD_UNREAD; then
    tp_t_unread "orchestrator" "$TP_T_ORCH_WHY" "the TridentOrchestrator CRD"
  elif $TP_T_CRD && [ "$TP_T_ORCH_RC" -ne 0 ]; then
    tp_t_unread "orchestrator" "$TP_T_ORCH_WHY" "the TridentOrchestrator list"
  fi
  TP_T_BE1=$($K get tridentbackendconfigs -A --no-headers 2>"$TP_T_ERR"); TP_T_BE1_RC=$?
  TP_T_BE1_WHY=""; [ "$TP_T_BE1_RC" -ne 0 ] && TP_T_BE1_WHY=$(tp_t_why)
  TP_T_BE2=$($K get tridentbackends -A --no-headers 2>"$TP_T_ERR"); TP_T_BE2_RC=$?
  TP_T_BE2_WHY=""; [ "$TP_T_BE2_RC" -ne 0 ] && TP_T_BE2_WHY=$(tp_t_why)
  TP_T_BE=$( { [ "$TP_T_BE1_RC" -eq 0 ] && printf '%s\n' "$TP_T_BE1"; [ "$TP_T_BE2_RC" -eq 0 ] && printf '%s\n' "$TP_T_BE2"; } | grep -c . )
  if [ "${TP_T_BE:-0}" -gt 0 ]; then
    echo "   backends     $TP_T_BE record(s) found (see the backends section below)"
    { [ "$TP_T_BE1_RC" -ne 0 ] || [ "$TP_T_BE2_RC" -ne 0 ]; } && echo "                one of the two backend lists could not be read, so there may be more."
  elif [ "$TP_T_BE1_RC" -ne 0 ] || [ "$TP_T_BE2_RC" -ne 0 ]; then
    tp_t_unread "backends    " "${TP_T_BE1_WHY:-$TP_T_BE2_WHY}" "the backend list"
    echo "                Whether a backend exists was NOT checked."
  else
    echo "   backends     no backend yet, so there is nowhere to provision a volume."
  fi
elif [ -n "$TP_T_OPERATOR" ] || $TP_T_CRD; then
  echo "   OPERATOR INSTALLED, NOTHING DEPLOYED FROM IT"
  if [ -n "$TP_T_OPERATOR" ]; then
    printf '%s\n' "$TP_T_OPERATOR" | awk '{printf "   operator     %s in namespace %s   image %s\n", $2, $1, $3}'
  else
    echo "   operator     its CRD (tridentorchestrators.trident.netapp.io) is here but no trident-operator Deployment was found."
  fi
  if $TP_T_CRD_UNREAD; then
    tp_t_unread "orchestrator" "$TP_T_ORCH_WHY" "the TridentOrchestrator CRD"
  elif [ "$TP_T_ORCH_RC" -ne 0 ]; then
    tp_t_unread "orchestrator" "$TP_T_ORCH_WHY" "the TridentOrchestrator list"
  else
    echo "   There is no TridentOrchestrator, so no Trident controller is running and no backend exists."
    echo "   The destination does not exist yet. It is built during the engagement."
  fi
elif [ "$TP_T_RC" -ne 0 ] || $TP_T_CRD_UNREAD; then
  echo "   unknown: the Deployments or the TridentOrchestrator CRD of this cluster could not be"
  echo "   read, so whether Trident or its operator is installed was NOT checked."
  [ -n "$TP_T_DEPLOYS_WHY$TP_T_ORCH_WHY" ] && echo "   kubectl said: ${TP_T_DEPLOYS_WHY:-$TP_T_ORCH_WHY}"
else
  echo "   NOT INSTALLED — no Trident operator, no orchestrator and no controller found in any"
  echo "   namespace. The destination does not exist yet. It is built during the engagement."
fi
[ "$TP_T_ERR" = /dev/null ] || rm -f "$TP_T_ERR"
echo "   Qtree import is Tech Preview from 26.06. Below that an"
echo "   ontap-nas-economy destination cannot be adopted."
echo
echo "-- Nodes --"
if tp_read "the node list" "$TP_RD/tp-nodes.$TP_RUN" $K get nodes -o custom-columns=NAME:.metadata.name,VERSION:.status.nodeInfo.kubeletVersion,CPU:.status.allocatable.cpu,MEM:.status.allocatable.memory --no-headers; then
  if [ -s "$TP_RD/tp-nodes.$TP_RUN" ]; then sed 's/^/   /' "$TP_RD/tp-nodes.$TP_RUN"
  else echo "   the API answered and listed no nodes"; fi
fi
rm -f "$TP_RD/tp-nodes.$TP_RUN"
echo "-- Node load (for concurrency) --"
if [ "${TP_CLI:-$K}" = oc ]; then oc adm top nodes 2>&1; else $K top nodes 2>&1; fi | sed 's/^/   /' | head -6
echo "   If that failed there is no metrics-server: concurrency becomes an"
echo "   ESTIMATE, not a measurement. Say so rather than quoting the number."

echo
echo "-- Node memory and the XCP copy engine (read-only) --"
# XCP is started on a node only when the node reports this much memory
# available. The product's own default is 4096 and the chart value is
# xcp.minFreeMiB, so the same number can be given here when it was lowered.
TP_XCP_MIN_MIB=2560
case "${TP_XCP_MIN_FREE_MIB:-}" in ''|*[!0-9]*|0) ;; *) TP_XCP_MIN_MIB=$TP_XCP_MIN_FREE_MIB ;; esac
TP_XCP_COPIER_MIB=300      # one XCP copy or sync process, measured at 200 to 300
TP_XCP_VERIFY_MIB=722      # one xcp verify, measured
TP_XCP_FLOOR_MIB=2048      # XCP itself refuses to start below this
if ! $HAVE_JQ; then
  echo "   skipped: jq is missing here, and the node memory cannot be summed without it."
else
  TP_NM_DIR=$(mktemp -d 2>/dev/null || echo "")
  TP_NM_NODES_OK=0; TP_NM_PODS_OK=0; TP_NM_METRICS_OK=0
  if [ -n "$TP_NM_DIR" ]; then
    TP_RD_QUIET=1 tp_read "the node documents" "$TP_NM_DIR/nodes" $K get nodes -o json && TP_NM_NODES_OK=1
    [ "$TP_NM_NODES_OK" = 1 ] || TP_NM_WHY=$TP_WHY
    TP_RD_QUIET=1 tp_read "the pod list (cluster-wide)" "$TP_NM_DIR/pods" $K get pods -A -o json && TP_NM_PODS_OK=1
    TP_NM_STREAM=false
    if [ -n "${TP_NS_FILE:-}" ] && [ "${TP_NS_PASS:-}" != "0" ]; then TP_NM_STREAM=true; fi
    TP_RD_QUIET=1 tp_read "the node metrics" "$TP_NM_DIR/metrics" $K get --raw /apis/metrics.k8s.io/v1beta1/nodes \
      && jq -e '(.items // []) | length > 0' "$TP_NM_DIR/metrics" >/dev/null 2>&1 && TP_NM_METRICS_OK=1
    [ "$TP_NM_PODS_OK" = 1 ] || echo '{"items":[]}' >"$TP_NM_DIR/pods"
    [ "$TP_NM_METRICS_OK" = 1 ] || echo '{"items":[]}' >"$TP_NM_DIR/metrics"
  fi
  if [ "$TP_NM_NODES_OK" != 1 ]; then
    echo "   unknown: the nodes could not be read${TP_NM_WHY:+ ($TP_NM_WHY)}."
  else
    echo "   XCP starts with ${TP_XCP_MIN_MIB} MiB free on the node. One copier takes about ${TP_XCP_COPIER_MIB} MiB and a verify about ${TP_XCP_VERIFY_MIB} MiB."
    { if ${TP_NM_STREAM:-false}; then
      python3 -I "${TP_NS_FILE:-}" nodes "$TP_NM_DIR/nodes" "$TP_NM_DIR/pods" "$TP_NM_DIR/metrics" "$TP_NM_PODS_OK" \
        "$TP_XCP_MIN_MIB" "$TP_XCP_COPIER_MIB"
    else
    jq -r --slurpfile pods "$TP_NM_DIR/pods" --slurpfile met "$TP_NM_DIR/metrics" \
      --argjson t "$TP_XCP_MIN_MIB" --argjson c "$TP_XCP_COPIER_MIB" \
      --argjson podsok "$TP_NM_PODS_OK" '
      def q: if . == null then null else
          ((tostring | try capture("^(?<n>[0-9.]+([eE][+-]?[0-9]+)?)(?<u>[A-Za-z]*)$") catch null) as $m
           | if $m == null then null else
               ({"":1,"m":0.001,"k":1e3,"M":1e6,"G":1e9,"T":1e12,"P":1e15,"E":1e18,
                 "Ki":1024,"Mi":1048576,"Gi":1073741824,"Ti":1099511627776,
                 "Pi":1125899906842624,"Ei":1152921504606846976}[$m.u]) as $f
               | if $f == null then null else ($m.n | tonumber) * $f end
             end) end;
      def mib: if . == null then null else ((. / 1048576) | floor) end;
      def fit($free): if $free == null then "unknown"
                      elif $free < $t then "0"
                      else ((($free - $t) / $c) | floor + 1 | tostring) end;
      def pod_req: ((.spec.containers // []) | map(.resources.requests.memory | q // 0) | add // 0) as $sum
                   | ((.spec.initContainers // []) | map(.resources.requests.memory | q // 0) | max // 0) as $init
                   | ([$sum, $init] | max);
      ($pods[0].items // []) as $pl
      | (reduce ($pl[] | select(.spec.nodeName != null and .spec.nodeName != ""
                                and (.status.phase != "Succeeded") and (.status.phase != "Failed"))) as $p
           ({}; .[$p.spec.nodeName] += ($p | pod_req))) as $req
      | (reduce (($met[0].items // [])[]) as $m ({}; .[$m.metadata.name] = ($m.usage.memory | q))) as $use
      | .items[]
      | .metadata.name as $n
      | (.status.allocatable.memory | q | mib) as $alloc
      | (if $podsok == 1 then (($req[$n] // 0) | mib) else null end) as $r
      | (if $alloc != null and $r != null then $alloc - $r else null end) as $fr
      | (if $alloc != null and $use[$n] != null then $alloc - ($use[$n] | mib) else null end) as $fm
      | [ $n,
          (if $alloc == null then "unknown" else "\($alloc) MiB" end),
          (if $r == null then "unknown" else "\($r) MiB" end),
          (if $fr == null then "unknown" else "\($fr) MiB" end),
          (if $fm == null then "not available" else "\($fm) MiB" end),
          fit($fr),
          (if $fm == null then "not available" else fit($fm) end) ]
      | @tsv' "$TP_NM_DIR/nodes" 2>/dev/null \
      | awk -F'\t' '{ printf "   %-22s allocatable %s, requested %s, free by requests %s, free now %s | XCP copiers: %s by requests, %s by free memory\n", $1, $2, $3, $4, $5, $6, $7 }'
    fi; } >"$TP_NM_DIR/table" 2>/dev/null
    TP_NM_RC=$?
    if [ "$TP_NM_RC" = 0 ] && [ -s "$TP_NM_DIR/table" ]; then
      cat "$TP_NM_DIR/table"
    else
      echo "   unknown: the memory of each node could not be worked out from what was read."
    fi
    [ "$TP_NM_PODS_OK" = 1 ] || echo "   Pod requests unknown: the pods could not be read, so no node count by requests is given."
    if [ "$TP_NM_METRICS_OK" != 1 ]; then
      echo "   Free now: unknown. There is no metrics server (or it was not readable) here,"
      echo "   so the count by free memory is not given and nothing is estimated in its place."
    fi
    echo "   How it is counted: free is the allocatable memory minus the memory the pods on the node"
    echo "   request (what the scheduler sees) or minus the measured use. Copiers = (free - ${TP_XCP_MIN_MIB}) / ${TP_XCP_COPIER_MIB} + 1,"
    echo "   because the guard asks for ${TP_XCP_MIN_MIB} MiB free as each copier starts and each running one"
    echo "   takes about ${TP_XCP_COPIER_MIB} MiB. XCP refuses below ${TP_XCP_FLOOR_MIB} MiB whatever the threshold. Each claim has its own"
    echo "   copier, so in a mass migration they add up on the node that holds them. If the threshold was"
    echo "   lowered in the chart (xcp.minFreeMiB), run this again with TP_XCP_MIN_FREE_MIB set to it."
  fi
  [ -n "$TP_NM_DIR" ] && rm -rf "$TP_NM_DIR"
fi

echo
echo "-- Can the nodes run the copy image? --"
# An OPTIONAL test, and it was read as an error and as a requirement for
# alpine:3.19. The image the nodes must be able to pull is Trident Port's own,
# from its registry: the copy pods run the product's own image (alpine is only
# the last resort when no product image is named), and Trident needs none of
# this. What the test pulls is a small public image, only to see whether the
# nodes can reach a registry at all. On a cluster with no route to the public
# internet it is expected to fail, and that means nothing.
[ -n "$TP_PROBE_IMAGE" ] || TP_PROBE_IMAGE=alpine:3.19
if $TP_PROBE_PULL; then
  echo "   Test image: $TP_PROBE_IMAGE (a small stand-in used only to test the way out to a registry)"
  $K run tp-pull-probe --image="$TP_PROBE_IMAGE" --restart=Never --command -- sh -c 'echo ok' >/dev/null 2>&1
  $K wait --for=jsonpath='{.status.phase}'=Succeeded pod/tp-pull-probe --timeout=90s >/dev/null 2>&1 \
    && echo "   OK — the nodes pulled and ran $TP_PROBE_IMAGE, so they can reach a registry" \
    || { echo "   THE TEST POD DID NOT RUN. Only this optional test failed: the nodes could not"
         echo "   pull or run $TP_PROBE_IMAGE. That says nothing about Trident or about the"
         echo "   product, and on a cluster with no route to the public internet it is expected."
         echo "   The image that matters is Trident Port's own, from its registry. To test with"
         echo "   an image your registry serves, run again with --probe-image <registry>/<image>:<tag>"
         echo "   Events from the test pod:"
         $K describe pod tp-pull-probe 2>/dev/null | sed -n '/Events:/,$p' | tail -8 | sed 's/^/     /'; }
  $K delete pod tp-pull-probe --ignore-not-found >/dev/null 2>&1
else
  echo "   NOT RUN. This is an optional test and not a failure. It starts one pod, and this"
  echo "   script otherwise writes nothing, so it only runs when asked for."
  echo "   The image the nodes must be able to pull is Trident Port's own, from its registry."
  echo "   This test does not check that one. It pulls a small public image (alpine:3.19 by"
  echo "   default) only to see whether the nodes can reach a registry at all."
  echo "   That image is not a requirement of the product, and Trident does not need it."
  echo "   To run it anyway: --probe-pull, and --probe-image <registry>/<image>:<tag> to use"
  echo "   an image your own registry serves."
fi
echo "   Wait for Succeeded, not Ready: the container prints and exits, so a"
echo "   Ready condition is never satisfied and the wait times out for a"
echo "   reason that belongs to the wait."

# ============================================================================
sec "B. WHAT EXISTS TODAY — the source side"

echo "-- StorageClasses --"
tp_show "the StorageClass list" $K get sc -o custom-columns=NAME:.metadata.name,PROVISIONER:.provisioner,RECLAIM:.reclaimPolicy,BINDING:.volumeBindingMode --no-headers

echo
echo "-- Trident backends: where the array is, which SVM, which driver --"
echo "   (a backend made with tridentctl has NO tbc; that is normal)"
TP_MGMT_COL=",MGMT:.spec.managementLIF"
command -v python3 >/dev/null 2>&1 || TP_MGMT_COL=""
tp_show "the TridentBackendConfig list" $K get tbc -n trident -o custom-columns=NAME:.metadata.name,BACKEND:.spec.backendName,DRIVER:.spec.storageDriverName,SVM:.spec.svm$TP_MGMT_COL,DATA:.spec.dataLIF,PREFIX:.spec.storagePrefix,SECRET:.spec.credentials.name --no-headers
tp_show "the TridentBackend list" $K get tbe -n trident -o custom-columns=NAME:.metadata.name,BACKEND:.backendName,STATE:.state,ONLINE:.online --no-headers
echo "   Anything but online provisions nothing, and the failure shows up on"
echo "   a PVC stuck Pending rather than on the backend."
if tp_read "the tridentctl backend list" "$TP_RD/tp-tctl.$TP_RUN" $K exec -n trident deploy/trident-controller -c trident-main -- tridentctl get backend -o json; then
# tridentctl nests everything under .config and spells the driver differently
# from the TBC.
tp_only tridentctl < "$TP_RD/tp-tctl.$TP_RUN"
fi
rm -f "$TP_RD/tp-tctl.$TP_RUN"

# The prefix decides whether a NEW backend collides with this one, and
# neither the TBC nor tridentctl reported it as a string on a real cluster —
# both printed an empty object. It is in plain sight in the internal names,
# so it is derived rather than reported as absent.
if $HAVE_JQ; then
  DERIVED=""
  if tp_read "the TridentVolume documents (prefixes in use)" "$TP_RD/tp-dv.$TP_RUN" $K get tridentvolumes -n trident -o json; then
    DERIVED=$(jq -r '[.items[]? | .config.internalName // ""
              | capture("^(?<p>.*?)pvc_") | .p] | unique | .[]' < "$TP_RD/tp-dv.$TP_RUN" 2>/dev/null)
  fi
  rm -f "$TP_RD/tp-dv.$TP_RUN"
  [ -n "$DERIVED" ] && {
    echo "   prefixes actually in use, read from the volume names:"
    echo "$DERIVED" | sed 's/^/     /'
  }
fi

echo
echo "-- Every CSI driver installed, and how it treats ownership --"
# fsGroupPolicy is the one that matters here. A driver set to None does not
# let the kubelet chown the volume, so file ownership is whatever the copy
# wrote — and a copy that ran as the wrong uid produces an application that
# starts and cannot read its own data.
tp_show "the CSIDriver list" $K get csidrivers -o custom-columns=NAME:.metadata.name,ATTACH:.spec.attachRequired,FSGROUP:.spec.fsGroupPolicy --no-headers
echo "   A provisioner here with no StorageClass above it is a driver"
echo "   somebody installed and nothing uses. A StorageClass whose"
echo "   provisioner is NOT here provisions nothing at all."

# Only when the source is vSphere CSI. A limit nobody hits until they do,
# and then it is at 3am: a node takes at most 59 vSphere volumes across its
# four PVSCSI controllers, and the 60th claim schedules nowhere with an error
# that talks about the pod, not about the controller that is full.
#
# It is NOT doubled by migrating. The destination is an ONTAP volume — NFS or
# iSCSI from the guest — and neither takes a PVSCSI slot; the source is
# already attached and the copy pod mounts that same claim. What this says is
# how much room the estate has, which decides where anything can be placed.
TP_RD_QUIET=1 tp_read "the CSIDriver names (vSphere check)" "$TP_RD/tp-csin.$TP_RUN" $K get csidrivers -o name
if grep -q "csi.vsphere.vmware.com" "$TP_RD/tp-csin.$TP_RUN" 2>/dev/null; then
  echo
  echo "-- vSphere CSI: volumes attached per node (limit 59) --"
  if ! tp_read "the VolumeAttachment list" "$TP_RD/tp-va.$TP_RUN" $K get volumeattachment -o json; then
    echo "   The attached count per node was not computed."
  else
  python3 -c '
import json, sys, collections
try:
    items = json.load(sys.stdin).get("items", [])
except Exception:
    print("   could not read volumeattachments"); raise SystemExit
per = collections.Counter()
for va in items:
    spec = va.get("spec", {})
    if spec.get("attacher") != "csi.vsphere.vmware.com":
        continue
    if not (va.get("status") or {}).get("attached"):
        continue
    per[spec.get("nodeName", "?")] += 1
if not per:
    print("   none attached right now")
else:
    for node, n in sorted(per.items(), key=lambda kv: -kv[1]):
        room = 59 - n
        flag = ""
        if room <= 0:
            flag = "   <- FULL: nothing more schedules here"
        elif room <= 10:
            flag = "   <- %d left" % room
        print("   %-42s %2d/59%s" % (node, n, flag))
' < "$TP_RD/tp-va.$TP_RUN" || { tp_note_unread "the VolumeAttachment list" "could not be parsed"; echo "   unknown: the VolumeAttachment list could not be parsed."; }
  fi
  rm -f "$TP_RD/tp-va.$TP_RUN"
  echo "   A node at 59 takes no more vSphere volumes, and the pod that"
  echo "   wanted one stays Pending saying nothing about controllers."
fi

echo
echo "-- Snapshot support --"
tp_show "the VolumeSnapshotClass list" $K get volumesnapshotclass -o custom-columns=NAME:.metadata.name,DRIVER:.driver --no-headers
case $? in
  0) ;;
  2) echo "   none — the snapshot mode is unavailable (this cluster has no VolumeSnapshotClass type)" ;;
esac
echo "   may create volumesnapshots: $(tp_can_i "the permission to create volumesnapshots" create volumesnapshots)"
echo "   Present, absent and FORBIDDEN are three different answers."
# VolumeGroupSnapshot: crash-consistent across every claim in a group, so a
# namespace of claims can be cut over at one instant instead of one at a
# time. GA in Kubernetes 1.36. It only helps when EVERY claim in the
# namespace has a class registered for its driver — one that has not is one
# that cuts over separately, and then the group was not consistent after all.
VGS=""; TP_VGS_OK=true
if tp_read "the VolumeGroupSnapshotClass list" "$TP_RD/tp-vgs.$TP_RUN" $K get volumegroupsnapshotclasses -o custom-columns=NAME:.metadata.name,DRIVER:.driver --no-headers; then
  VGS=$(cat "$TP_RD/tp-vgs.$TP_RUN")
else
  [ $? -eq 2 ] || TP_VGS_OK=false
fi
rm -f "$TP_RD/tp-vgs.$TP_RUN"
if ! $TP_VGS_OK; then
  :
elif [ -n "$VGS" ]; then
  echo "   VolumeGroupSnapshotClasses (crash-consistent multi-claim cutover):"
  echo "$VGS" | sed 's/^/     /'
else
  echo "   no VolumeGroupSnapshotClass — a namespace's claims cut over one"
  echo "   at a time, not at one instant"
fi

echo
echo "-- Ceph / ODF storage topology (read-only) --"
# Whether a Ceph or ODF source is one cluster per site, replicated, or
# stretched decides what the NetApp side has to answer for. Every read is a
# plain get. Not installed, empty and refused are three different answers: a
# refused read is "unknown, needs read on X" and is never taken as absent.
# The reading logic is the product's own, embedded below verbatim (a
# test keeps the two identical) because this script runs where the product is
# not installed. Nothing here has been measured against a real stretch cluster.
TP_CEPH_DIR=$(mktemp -d 2>/dev/null)
if [ -z "$TP_CEPH_DIR" ] || ! command -v python3 >/dev/null 2>&1; then
  echo "   unknown: python3 or a scratch directory is missing here, so the Ceph topology was NOT read."
else
  for TP_CEPH_RES in cephclusters.ceph.rook.io storageclusters.ocs.openshift.io \
      cephblockpools.ceph.rook.io cephfilesystems.ceph.rook.io \
      cephrbdmirrors.ceph.rook.io cephfilesystemmirrors.ceph.rook.io \
      volumereplications.replication.storage.openshift.io \
      volumereplicationclasses.replication.storage.openshift.io \
      drpolicies.ramendr.openshift.io drplacementcontrols.ramendr.openshift.io \
      storageclasses.storage.k8s.io nodes persistentvolumeclaims; do
    if $K get "$TP_CEPH_RES" -A -o json >"$TP_CEPH_DIR/$TP_CEPH_RES.json" 2>"$TP_CEPH_DIR/err"; then
      echo ok >"$TP_CEPH_DIR/$TP_CEPH_RES.state"
    elif grep -qi "doesn't have a resource type\|could not find the requested resource\|notfound\|not found" "$TP_CEPH_DIR/err"; then
      echo absent >"$TP_CEPH_DIR/$TP_CEPH_RES.state"
    else
      echo "unknown $(tail -n 1 "$TP_CEPH_DIR/err" | cut -c1-160)" >"$TP_CEPH_DIR/$TP_CEPH_RES.state"
      tp_note_unread "the $TP_CEPH_RES list (Ceph topology)" "$(tail -n 1 "$TP_CEPH_DIR/err" | cut -c1-160)"
    fi
  done
  python3 - "$TP_CEPH_DIR" <<'TP_CEPH_PY'
"""The storage topology of a Ceph or ODF source, read and never changed.

WHY THIS EXISTS. A customer who runs Ceph (or OpenShift Data Foundation) has
usually been sold, or has bought, a topology: one Ceph stretched over two
sites, two clusters that replicate to each other, or two clusters that know
nothing about each other. What the NetApp side has to promise depends on
which one it is. This reads it from the cluster and states it in one line.

HOW IT STAYS HONEST. Every read arrives as one of three states and they are
never merged:

    ok       the list was read (it may be empty)
    absent   the CRD or resource type is not installed on this cluster
    unknown  the read failed, usually Forbidden, and nothing can be said

Only ``absent`` is an absence. A forbidden read is reported as
"unknown, needs read on X" and it blocks the line "independent Ceph per
cluster, no replication", because that sentence is a claim about everything
that was NOT found.

THE FILE IS SELF-CONTAINED ON PURPOSE (standard library only). The
pre-engagement script runs on a machine that has no copy of the product, so
this exact text is embedded in ``pre-engagement/tp-pre.sh`` and a test
compares the two byte for byte. Edit it here, then re-embed.

Nothing in this module is verified against a real Ceph stretch cluster.
It reads the documented fields of the Rook, ODF, csi-addons and Ramen APIs.
"""

import json
import os
import re
import sys

OK, ABSENT, UNKNOWN = "ok", "absent", "unknown"

# Resource -> what it tells. The order is the order of the report.
CEPHCLUSTERS = "cephclusters.ceph.rook.io"
STORAGECLUSTERS = "storageclusters.ocs.openshift.io"
BLOCKPOOLS = "cephblockpools.ceph.rook.io"
FILESYSTEMS = "cephfilesystems.ceph.rook.io"
RBDMIRRORS = "cephrbdmirrors.ceph.rook.io"
FSMIRRORS = "cephfilesystemmirrors.ceph.rook.io"
VOLREPS = "volumereplications.replication.storage.openshift.io"
VOLREPCLASSES = "volumereplicationclasses.replication.storage.openshift.io"
DRPOLICIES = "drpolicies.ramendr.openshift.io"
DRPCS = "drplacementcontrols.ramendr.openshift.io"
STORAGECLASSES = "storageclasses.storage.k8s.io"
NODES = "nodes"
CLAIMS = "persistentvolumeclaims"

#: Read with ``get <name> -A -o json``, in this order.
RESOURCES = (CEPHCLUSTERS, STORAGECLUSTERS, BLOCKPOOLS, FILESYSTEMS,
             RBDMIRRORS, FSMIRRORS, VOLREPS, VOLREPCLASSES, DRPOLICIES,
             DRPCS, STORAGECLASSES, NODES, CLAIMS)

LABELS = {
    CEPHCLUSTERS: "Rook CephCluster",
    STORAGECLUSTERS: "ODF StorageCluster",
    BLOCKPOOLS: "CephBlockPool mirroring",
    FILESYSTEMS: "CephFilesystem mirroring",
    RBDMIRRORS: "CephRBDMirror",
    FSMIRRORS: "CephFilesystemMirror",
    VOLREPS: "VolumeReplication",
    VOLREPCLASSES: "VolumeReplicationClass",
    DRPOLICIES: "ODF DRPolicy",
    DRPCS: "ODF DRPlacementControl",
}

#: The replication rows, each present, absent, not installed or unknown.
REPLICATION = (BLOCKPOOLS, FILESYSTEMS, RBDMIRRORS, FSMIRRORS, VOLREPS,
               VOLREPCLASSES, DRPOLICIES, DRPCS)

SUMMARY_INDEPENDENT = "independent Ceph per cluster, no replication"
SUMMARY_ASYNC = ("asynchronous replication "
                 "(RBD mirroring / ODF Regional-DR)")
SUMMARY_STRETCH = ("synchronous stretch cluster "
                   "(ODF Metro-DR / Ceph stretch mode)")

#: Said as information, never as a promise.
IMPLICATIONS = {
    "stretch": (
        "A synchronous or stretched expectation maps on the NetApp side "
        "to SnapMirror active sync. That is SAN today, and NAS only from "
        "ONTAP 9.19.1 at SVM level. Trident's own replication is "
        "asynchronous, so it does not meet this expectation by itself."),
    "async": (
        "An asynchronous replication expectation maps on the NetApp side "
        "to SnapMirror asynchronous. Trident's own replication is "
        "asynchronous too."),
    "independent": (
        "Nothing here is replicated between clusters, so any replication "
        "the customer expects on the NetApp side is new scope to confirm. "
        "SnapMirror asynchronous is the usual answer and SnapMirror active "
        "sync is the one for synchronous needs. Trident's own replication "
        "is asynchronous."),
    "unknown": (
        "Ask the customer how the Ceph clusters are meant to protect each "
        "other, because the cluster could not say. Do not assume a "
        "replication or a stretch expectation either way."),
    "none": "",
}

_ZERO_INTERVALS = ("0", "0s", "0m", "0h")
_UNITS = {"Ki": 2 ** 10, "Mi": 2 ** 20, "Gi": 2 ** 30, "Ti": 2 ** 40,
          "Pi": 2 ** 50, "Ei": 2 ** 60, "k": 10 ** 3, "M": 10 ** 6,
          "G": 10 ** 9, "T": 10 ** 12, "P": 10 ** 15, "E": 10 ** 18}


def read(state, items=None, why=""):
    """One read, in the shape the analysis wants."""
    return {"state": state, "items": list(items or []), "why": why or ""}


def _get(spec, *path):
    for key in path:
        if not isinstance(spec, dict):
            return None
        spec = spec.get(key)
    return spec


def _items(reads, key):
    return (reads.get(key) or {}).get("items") or []


def _state(reads, key):
    got = reads.get(key)
    return got.get("state", UNKNOWN) if got else UNKNOWN


def _name(obj):
    return (obj.get("metadata") or {}).get("name", "")


def _namespace(obj):
    return (obj.get("metadata") or {}).get("namespace", "")


def quantity_bytes(text):
    """Bytes in a Kubernetes quantity, 0 when it cannot be read."""
    match = re.match(r"^\s*([0-9.]+)\s*([A-Za-z]*)\s*$", str(text or ""))
    if not match:
        return 0
    number, unit = match.groups()
    try:
        return int(float(number) * (_UNITS.get(unit, 1) if unit != "m"
                                    else 0.001))
    except ValueError:
        return 0


def human(size):
    for unit, power in (("TiB", 40), ("GiB", 30), ("MiB", 20)):
        if size >= 2 ** power:
            return "%.1f %s" % (size / 2 ** power, unit)
    return "%d B" % size


def _is_true(value):
    return value is True or str(value).lower() == "true"


def _cluster_facts(reads):
    """What the CephCluster and StorageCluster objects say about the layout."""
    facts = {"rookStretch": [], "odfArbiter": False, "flexibleScaling": False,
             "failureDomain": "", "failureDomainKey": "", "clusters": 0}
    for cluster in _items(reads, CEPHCLUSTERS):
        facts["clusters"] += 1
        stretch = _get(cluster, "spec", "mon", "stretchCluster")
        zones = (stretch or {}).get("zones") or []
        if zones:
            facts["rookStretch"].append({
                "cluster": _name(cluster),
                "label": stretch.get("failureDomainLabel", ""),
                "zones": [z.get("name", "") for z in zones],
                "arbiter": [z.get("name", "") for z in zones
                            if _is_true(z.get("arbiter"))],
            })
    for odf in _items(reads, STORAGECLUSTERS):
        facts["clusters"] += 1
        if _is_true(_get(odf, "spec", "arbiter", "enable")):
            facts["odfArbiter"] = True
            facts["odfArbiterLocation"] = (
                _get(odf, "spec", "nodeTopologies", "arbiterLocation") or "")
        if _is_true(_get(odf, "spec", "flexibleScaling")):
            facts["flexibleScaling"] = True
        facts["failureDomain"] = (facts["failureDomain"]
                                  or _get(odf, "status", "failureDomain")
                                  or "")
        facts["failureDomainKey"] = (
            facts["failureDomainKey"]
            or _get(odf, "status", "failureDomainKey") or "")
    return facts


def _domains(reads, facts):
    """Failure domains Ceph can use, counted from the node labels."""
    key = (next((s["label"] for s in facts["rookStretch"] if s["label"]), "")
           or facts["failureDomainKey"] or "topology.kubernetes.io/zone")
    nodes = _items(reads, NODES)
    storage = [n for n in nodes if "cluster.ocs.openshift.io/openshift-storage"
               in ((n.get("metadata") or {}).get("labels") or {})]
    chosen = storage or nodes
    values = sorted({((n.get("metadata") or {}).get("labels") or {}).get(key)
                     for n in chosen} - {None, ""})
    return {"key": key, "values": values, "nodesLooked": len(chosen),
            "storageNodesLabelled": bool(storage),
            "read": _state(reads, NODES) == OK}


def _backing(storage_class, reads):
    """Which pool or filesystem backs a Ceph CSI class, and is it mirrored."""
    provisioner = storage_class.get("provisioner", "")
    params = storage_class.get("parameters") or {}
    if ("." + provisioner).endswith(".rbd.csi.ceph.com"):
        kind, name, source, key = ("block", params.get("pool", ""),
                                   BLOCKPOOLS, BLOCKPOOLS)
    elif ("." + provisioner).endswith(".cephfs.csi.ceph.com"):
        kind, name, source, key = ("filesystem", params.get("fsName", ""),
                                   FILESYSTEMS, FILESYSTEMS)
    else:
        return None
    row = {"class": _name(storage_class), "kind": kind, "backing": name,
           "mirrored": None, "mirrorMode": ""}
    if _state(reads, source) != OK:
        row["why"] = "the %s list could not be read" % LABELS[key]
        return row
    found = [o for o in _items(reads, source) if _name(o) == name]
    cluster_id = params.get("clusterID", "")
    narrowed = [o for o in found if _namespace(o) == cluster_id]
    found = narrowed or found
    if not found:
        row["why"] = "no %s named %s was found" % (
            "pool" if kind == "block" else "filesystem", name or "(none)")
        return row
    mirroring = _get(found[0], "spec", "mirroring") or {}
    row["mirrored"] = _is_true(mirroring.get("enabled"))
    row["mirrorMode"] = mirroring.get("mode", "") if row["mirrored"] else ""
    return row


def _claims(reads, classes):
    """Count and size of the claims per Ceph class, and how many of them
    carry a VolumeReplication."""
    replicated = {(_namespace(v), _get(v, "spec", "dataSource", "name"))
                  for v in _items(reads, VOLREPS)}
    out = {}
    for claim in _items(reads, CLAIMS):
        name = _get(claim, "spec", "storageClassName")
        if name not in classes:
            continue
        got = out.setdefault(name, {"claims": 0, "bytes": 0, "replicated": 0})
        got["claims"] += 1
        got["bytes"] += quantity_bytes(
            _get(claim, "status", "capacity", "storage")
            or _get(claim, "spec", "resources", "requests", "storage"))
        if (_namespace(claim), _name(claim)) in replicated:
            got["replicated"] += 1
    return out


def _replication_rows(reads):
    rows = []
    for key in REPLICATION:
        state = _state(reads, key)
        if state == ABSENT:
            word, count = "not installed", 0
        elif state == UNKNOWN:
            word, count = "unknown, needs read on %s" % key, 0
        elif key == BLOCKPOOLS:
            count = sum(1 for p in _items(reads, key)
                        if _is_true(_get(p, "spec", "mirroring", "enabled")))
            modes = sorted({_get(p, "spec", "mirroring", "mode") or "?"
                            for p in _items(reads, key)
                            if _is_true(_get(p, "spec", "mirroring",
                                             "enabled"))})
            word = ("present on %d of %d pools, mode %s" % (
                count, len(_items(reads, key)), ", ".join(modes))
                if count else "absent")
        elif key == FILESYSTEMS:
            count = sum(1 for f in _items(reads, key)
                        if _is_true(_get(f, "spec", "mirroring", "enabled")))
            word = ("present on %d of %d filesystems" % (
                count, len(_items(reads, key))) if count else "absent")
        else:
            count = len(_items(reads, key))
            word = "present (%d)" % count if count else "absent"
        rows.append({"resource": key, "label": LABELS[key], "state": state,
                     "count": count, "text": word})
    return rows


def _policy_kinds(reads):
    sync, asynchronous = 0, 0
    for policy in _items(reads, DRPOLICIES):
        interval = _get(policy, "spec", "schedulingInterval")
        if interval is None:
            continue
        if str(interval).strip().lower() in _ZERO_INTERVALS:
            sync += 1
        else:
            asynchronous += 1
    return sync, asynchronous


def analyse(reads):
    """The whole topology as a dict. ``reads`` maps each name in RESOURCES to
    ``read(...)``. A name that is missing counts as unknown."""
    facts = _cluster_facts(reads)
    domains = _domains(reads, facts)
    rows = _replication_rows(reads)
    by_key = {r["resource"]: r for r in rows}
    ceph_classes = []
    for storage_class in _items(reads, STORAGECLASSES):
        row = _backing(storage_class, reads)
        if row:
            ceph_classes.append(row)
    sizes = _claims(reads, {c["class"] for c in ceph_classes})
    for row in ceph_classes:
        row.update(sizes.get(row["class"],
                             {"claims": 0, "bytes": 0, "replicated": 0}))
    sync_policies, async_policies = _policy_kinds(reads)

    stretch_signals = []
    for s in facts["rookStretch"]:
        stretch_signals.append(
            "Rook stretch mode on %s, zones %s%s" % (
                s["cluster"] or "a CephCluster", ", ".join(s["zones"]),
                (", arbiter %s" % ", ".join(s["arbiter"]))
                if s["arbiter"] else ""))
    if facts["odfArbiter"]:
        stretch_signals.append("ODF arbiter enabled")
    if sync_policies:
        stretch_signals.append("%d ODF DRPolicy with a zero scheduling "
                               "interval, which is synchronous" % sync_policies)

    async_signals = []
    if by_key[BLOCKPOOLS]["count"]:
        async_signals.append("RBD mirroring on a CephBlockPool")
    if by_key[FILESYSTEMS]["count"]:
        async_signals.append("mirroring on a CephFilesystem")
    for key, text in ((RBDMIRRORS, "a CephRBDMirror daemon"),
                      (FSMIRRORS, "a CephFilesystemMirror daemon"),
                      (VOLREPS, "VolumeReplication objects"),
                      (VOLREPCLASSES, "a VolumeReplicationClass")):
        if by_key[key]["count"]:
            async_signals.append(text)
    if async_policies:
        async_signals.append("%d ODF DRPolicy with a scheduling interval"
                             % async_policies)
    if by_key[DRPCS]["count"] and not stretch_signals:
        async_signals.append("ODF DRPlacementControl objects")

    needs = [r["resource"] for r in rows if r["state"] == UNKNOWN]
    cluster_needs = [k for k in (CEPHCLUSTERS, STORAGECLUSTERS)
                     if _state(reads, k) == UNKNOWN]
    cluster_needs += [k for k in (STORAGECLASSES,)
                      if _state(reads, k) == UNKNOWN]
    ceph_found = bool(facts["clusters"] or ceph_classes)
    external = ceph_classes and not facts["clusters"]

    if stretch_signals:
        verdict, summary = "stretch", SUMMARY_STRETCH
    elif async_signals:
        verdict, summary = "async", SUMMARY_ASYNC
    elif cluster_needs and not ceph_found:
        verdict = "unknown"
        summary = "unknown: needs read on %s" % ", ".join(cluster_needs)
    elif not ceph_found:
        verdict, summary = "none", "no Ceph or ODF storage found on this cluster"
    elif external:
        verdict = "unknown"
        summary = ("unknown: Ceph CSI classes exist but no Rook or ODF "
                   "cluster object does, so the Ceph is external and its "
                   "layout cannot be read from Kubernetes")
    elif needs or cluster_needs:
        verdict = "unknown"
        summary = "unknown: needs read on %s" % ", ".join(
            cluster_needs + needs)
    else:
        verdict, summary = "independent", SUMMARY_INDEPENDENT

    caveats = []
    if verdict in ("stretch", "async") and (needs or cluster_needs):
        caveats.append("Some reads were refused, so more may exist: needs "
                       "read on %s" % ", ".join(cluster_needs + needs))
    if verdict == "stretch" and async_signals:
        caveats.append("Asynchronous replication was found as well: "
                       + ", ".join(async_signals))
    if verdict in ("async", "independent"):
        caveats.append("Read from this cluster only. The peer cluster was "
                       "not queried, so the other side of a replication "
                       "is not confirmed")
    return {"verdict": verdict, "summary": summary,
            "implication": IMPLICATIONS[verdict],
            "signals": stretch_signals if verdict == "stretch"
            else async_signals,
            "caveats": caveats, "cluster": facts, "domains": domains,
            "replication": rows, "classes": ceph_classes,
            "needs": cluster_needs + needs}


def lines(found):
    """The report lines, without indentation."""
    out = ["Topology: %s" % found["summary"]]
    for text in found["signals"]:
        out.append("  seen: %s" % text)
    cluster = found["cluster"]
    if found["verdict"] != "none" or cluster["clusters"]:
        facts = []
        if cluster["failureDomain"]:
            facts.append("failure domain %s" % cluster["failureDomain"])
        if cluster["flexibleScaling"]:
            facts.append("flexible scaling on")
        if cluster["odfArbiter"]:
            facts.append("arbiter on")
        if facts:
            out.append("  ODF: %s" % ", ".join(facts))
        domains = found["domains"]
        if domains["read"]:
            out.append("  failure domains by node label %s: %d (%s)" % (
                domains["key"], len(domains["values"]),
                ", ".join(domains["values"]) or "no node carries it"))
        else:
            out.append("  failure domains: unknown, needs read on nodes")
        for row in found["replication"]:
            out.append("  %-26s %s" % (row["label"], row["text"]))
    for row in found["classes"]:
        if row["mirrored"] is None:
            where = "mirroring unknown, %s" % row.get("why", "")
        else:
            where = "mirrored" if row["mirrored"] else "not mirrored"
            if row["mirrorMode"]:
                where += ", mode %s" % row["mirrorMode"]
        if found["cluster"]["rookStretch"] or found["cluster"]["odfArbiter"]:
            where += ", stretched"
        out.append("  class %s: %s %s, %s, %d claim(s), %s%s" % (
            row["class"], row["kind"], row["backing"] or "(unnamed)", where,
            row["claims"], human(row["bytes"]),
            (", %d with a VolumeReplication" % row["replicated"])
            if row["replicated"] else ""))
    for text in found["caveats"]:
        out.append("  note: %s" % text)
    if found["implication"]:
        out.append("For the NetApp target: %s" % found["implication"])
    return out


def from_directory(path):
    """Reads saved by the shell: ``<name>.json`` and ``<name>.state``, where
    the state file holds ok, absent, or unknown followed by the reason."""
    reads = {}
    for key in RESOURCES:
        try:
            with open(os.path.join(path, key + ".state")) as handle:
                state = handle.read().strip()
        except OSError:
            reads[key] = read(UNKNOWN, why="not read")
            continue
        word, _sep, why = state.partition(" ")
        if word == OK:
            try:
                with open(os.path.join(path, key + ".json")) as handle:
                    items = json.load(handle).get("items") or []
                reads[key] = read(OK, items)
            except (OSError, ValueError):
                reads[key] = read(UNKNOWN, why="the answer was not JSON")
        else:
            reads[key] = read(ABSENT if word == ABSENT else UNKNOWN,
                              why=why)
    return reads


def main(argv):
    if not argv:
        print("usage: cephtopology DIRECTORY")
        return 2
    for line in lines(analyse(from_directory(argv[0]))):
        print("   " + line)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
TP_CEPH_PY
fi
[ -n "$TP_CEPH_DIR" ] && rm -rf "$TP_CEPH_DIR"

echo
echo "-- What is on the array behind each claim --"
tp_show "the TridentVolume list" $K get tridentvolumes -n trident -o custom-columns=PV:.config.name,INTERNAL:.config.internalName,POOL:.pool,SIZE:.config.size --no-headers | head -40
echo "   internalName is the FlexVol, qtree or LUN. With the economy drivers"
echo "   many claims share one FlexVol — and SnapMirror replicates the FlexVol."

# ============================================================================
sec "C. EVERY NAMESPACE, EVERY CLAIM — the migration proposal"
if [ -n "${TP_NS_UNREAD:-}" ]; then
  echo "  unknown: which namespaces hold a persistent volume, because the claim list could not be read ($TP_NS_UNREAD)"
else
  echo "  $NS_COUNT namespace(s) hold a persistent volume"
fi

# TridentBackendConfig, read for real : until now this
# only reached the printed report (section B, "$K get tbc -n trident" above)
# and a YAML draft at the end of this file — never the CSV, and never a
# `kubectl get tridentbackendconfigs.trident.netapp.io`, only the `tbc`
# shortname. A StorageClass names a Trident backend only through
# `parameters.backendType`, which is a DRIVER name, and more than one backend
# can share a driver, so the most this can honestly say per claim is "the
# backend(s) built with this driver" — never "the one backend that would
# serve this claim". Read across every namespace, unlike the rest of this
# file's `-n trident`: Trident is not always installed in a namespace
# literally called `trident`, and this is the one read here cheap enough to
# not assume it. Same silent-if-missing shape as every other optional read
# in this file: no CRD, no output, empty map, "-" in the column — never an
# error that cuts the rest of the report.
TP_SC_TBC_MAP='{}'
# fsType (StorageClass -> .parameters.fsType), same pattern as the
# backend map right below it, and read from the same `$K get sc -o json`
# rather than a second round-trip. Unlike the backend map this is NOT
# filtered to the Trident provisioner: fsType is a parameter every CSI
# driver's StorageClass can carry (ceph-rbd, longhorn, ...), and the source
# side of a pre-assessment is routinely not Trident at all — that is the
# whole reason this column exists: a source fsType that does not match what the
# destination StorageClass wants is exactly the choque this CSV is meant to
# surface before the migration, not at cutover.
TP_SC_FSTYPE_MAP='{}'
if $HAVE_JQ; then
  TP_SC_JSON=""
  # A read that failed is `unknown: <why>` in the backend column, never "-":
  # "-" says the class has no backend config, and a forbidden list says nothing.
  TP_SC_WHY=""; TP_TBC_WHY=""
  if tp_read "the StorageClass documents (the fsType and backend columns of the CSV are unknown without them)" "$TP_RD/tp-scj.$TP_RUN" $K get sc -o json; then
    TP_SC_JSON=$(cat "$TP_RD/tp-scj.$TP_RUN")
  else
    [ $? -eq 1 ] && TP_SC_WHY="unknown: the StorageClass list could not be read ($(tail -n 1 "$TP_UNREAD_LOG" | cut -f2))"
  fi
  rm -f "$TP_RD/tp-scj.$TP_RUN"
  tp_read "the TridentBackendConfig documents (the backend column of the CSV is unknown without them)" "$TP_RD/tp-tbcj.$TP_RUN" $K get tridentbackendconfigs.trident.netapp.io -A -o json
  [ $? -eq 1 ] && TP_TBC_WHY="unknown: the TridentBackendConfig list could not be read ($(tail -n 1 "$TP_UNREAD_LOG" | cut -f2))"
  TP_TBC_DRIVER_MAP=$(jq -c '
    ([.items[]? | select(.spec.storageDriverName != null and .spec.backendName != null)]
     | group_by(.spec.storageDriverName)
     | map({(.[0].spec.storageDriverName): ([.[].spec.backendName] | join("|"))})
     | add) // {}' "$TP_RD/tp-tbcj.$TP_RUN" 2>/dev/null)
  rm -f "$TP_RD/tp-tbcj.$TP_RUN"
  [ -z "$TP_TBC_DRIVER_MAP" ] && TP_TBC_DRIVER_MAP='{}'
  TP_SC_TBC_MAP=$(printf '%s' "$TP_SC_JSON" | jq -c --argjson drivers "$TP_TBC_DRIVER_MAP" --arg why "$TP_TBC_WHY" '
    ([.items[]? | select(.provisioner == "csi.trident.netapp.io") |
      (.parameters.backendType // "") as $driver |
      select($driver != "") |
      {(.metadata.name): ($drivers[$driver] // (if $why != "" then $why else "-" end))}]
     | add) // {}' 2>/dev/null)
  [ -z "$TP_SC_TBC_MAP" ] && TP_SC_TBC_MAP='{}'
  TP_SC_FSTYPE_MAP=$(printf '%s' "$TP_SC_JSON" | jq -c '
    ([.items[]? | {(.metadata.name): (.parameters.fsType // "-")}] | add) // {}' 2>/dev/null)
  [ -z "$TP_SC_FSTYPE_MAP" ] && TP_SC_FSTYPE_MAP='{}'
fi

# Column order: fsType sits next to tridentBackend — both answer "what would
# the destination need to match" — and annotations sits right after labels,
# the same key=value|-joined shape it already uses.
TP_ONE_PASS=false
if [ -n "${TP_NS_FILE:-}" ] && $HAVE_JQ && [ "${TP_NS_PASS:-}" != "0" ]; then TP_ONE_PASS=true; fi
printf 'namespace,claim,storageClass,volumeMode,accessModes,size,holder,ownerKind,fromTemplate,cutover,pod,pv,tridentBackend,fsType,labels,annotations,operator,operatorSupported,olmCsv,gitops,helmRelease,platform,route,destNameNote,claimState,createdBy,controlChain,certainty,evidence,copyOf,replicas,leader,storageClassSetIn,argoRepo,argoPath,pod_controller,customResource,snapshots,application,applicationType,gitRepo,gitPath,servesClaims\n' > "$CSV"

if $TP_ONE_PASS; then
  # The same lines and rows as the loop below, in one process over what was read.
  printf '%s\n' $NAMESPACES | TP_SC_TBC_MAP="$TP_SC_TBC_MAP" TP_SC_FSTYPE_MAP="$TP_SC_FSTYPE_MAP" TP_SC_WHY="${TP_SC_WHY:-}" \
    TP_UNREAD_LOG="$TP_UNREAD_LOG" TP_OUR_OWN_KIND="$TP_OUR_OWN_KIND" TP_OUR_OWN_GROUP="$TP_OUR_OWN_GROUP" \
    TP_OWNERSHIP_CONVENTIONS="$TP_OWNERSHIP_CONVENTIONS" python3 -I "${TP_NS_FILE:-}" claims "$CSV" \
    || { TP_ONE_PASS=false; echo "   unknown: the one-pass read of the namespaces failed, they are read one by one."; }
fi
TP_C_NAMESPACES=$NAMESPACES
$TP_ONE_PASS && TP_C_NAMESPACES=""
for NS in $TP_C_NAMESPACES; do
  [ -z "$NS" ] && continue
  echo
  echo "── $NS ─────────────────────────────────────────────────────────"
  tp_show "the claims of namespace $NS" $K get pvc -n "$NS" -o custom-columns=NAME:.metadata.name,SC:.spec.storageClassName,MODE:.spec.volumeMode,ACCESS:.spec.accessModes,SIZE:.status.capacity.storage,PHASE:.status.phase --no-headers

  if $HAVE_JQ; then
    echo "   workloads:"
    tp_read "the workloads of namespace $NS" "${TP_RD:-/tmp}/tp-w.$$" $K get deploy,sts,ds -n "$NS" -o json || true
    jq -r '.items[]? |
      "     \(.kind)/\(.metadata.name)  replicas=\(.spec.replicas // 1)" +
      # Declared is not running. A StatefulSet that says replicas=3 with one
      # pod up produces one claim, and the report then reads as if the script had
      # missed two. Say which it is, because a claim whose pod never started
      # may also hold nothing.
      (if ((.status.readyReplicas // 0) != (.spec.replicas // 1))
       then "  (\(.status.readyReplicas // 0) actually ready)" else "" end) +
      "  owner=\(((.metadata.ownerReferences // []) | map(.kind) | join(",")) // "-")" +
      (if ((.spec.volumeClaimTemplates // []) | length) > 0
       then "  vct=\((.spec.volumeClaimTemplates | map(.metadata.name) | join(",")))  -> PV-SWAP cutover"
       else "" end)' "${TP_RD:-/tmp}/tp-w.$$" 2>/dev/null

    # An operator above any of them means scaling what it manages achieves
    # nothing, because it reconciles back in seconds. Asked through the same
    # function section D uses — this line used to have its own weaker copy of
    # the question, and a namespace could be called operator-free here and
    # operator-owned there.
    OPERATOR=$(tp_operator_owners "$NS" "${TP_RD:-/tmp}/tp-w.$$" | awk -F'\t' '$3 != "ours"' | sort -u)
    TP_OWN_WHY=$(tp_owners_why "$NS")
    [ -n "$TP_OWN_WHY" ] && echo "   unknown: whether an operator owns anything here, because $TP_OWN_WHY."
    [ -n "$OPERATOR" ] && {
      echo "     *** OPERATOR-OWNED: the stop goes through its custom resource ***"
      echo "$OPERATOR" | awk -F'\t' '{printf "       %s/%s   %s\n", $1, $2, $3}'
    }

    # Fetched ONCE per namespace and kept on disk: "what mounts what" below,
    # the bare-pod check, the subPath check and the CSV row all ask this same
    # question of the same pods — this used to be four separate `$K get pods`
    # calls per namespace.
    tp_read "the pods of namespace $NS" "${TP_RD:-/tmp}/tp-p.$$" $K get pods -n "$NS" -o json || true

    echo "   what mounts what:"
    jq -r '
      .items[]? | . as $p | ($p.spec.volumes // [])[] |
      select(.persistentVolumeClaim) |
      "     \($p.metadata.name) -> \(.persistentVolumeClaim.claimName)"' "${TP_RD:-/tmp}/tp-p.$$" 2>/dev/null

    # Things that hold a claim and are NOT running right now. A CronJob has
    # no pod between firings, so it appears in neither the workload list nor
    # in what-mounts-what — and then it fires at three in the morning, in the
    # middle of the window, and takes the claim while the copy is running.
    # This is the one class of holder that cannot be found by looking at what
    # is up.
    SCHEDULED=""
    tp_read "the CronJobs and Jobs of namespace $NS" "${TP_RD:-/tmp}/tp-s.$$" $K get cronjob,job -n "$NS" -o json || echo '{"items":[]}' > "${TP_RD:-/tmp}/tp-s.$$"
    SCHEDULED=$(jq -r '
      .items[]? | . as $w
      | ((.spec.jobTemplate.spec.template.spec.volumes // [])
         + (.spec.template.spec.volumes // []))[]
      | select(.persistentVolumeClaim)
      | "     \(.persistentVolumeClaim.claimName)  <- \($w.kind)/\($w.metadata.name)"
        + (if $w.spec.schedule then "  schedule: \($w.spec.schedule)" else "" end)
        + (if $w.spec.suspend == true then "  (SUSPENDED)" else "" end)' \
      "${TP_RD:-/tmp}/tp-s.$$" 2>/dev/null | sort -u)
    rm -f "${TP_RD:-/tmp}/tp-s.$$"
    [ -n "$SCHEDULED" ] && {
      echo "   *** HOLDS A CLAIM AND IS NOT ALWAYS RUNNING ***"
      echo "$SCHEDULED"
      echo "     Suspend these before the window. A CronJob that fires during"
      echo "     the copy takes the claim from under it, and nothing above"
      echo "     reports it because between firings there is no pod."
    }

    # A claim held by a Pod with no controller above it. Found on a real
    # cluster: three postgres claims appeared under "what mounts what" and
    # in no workload, because the pods are bare. That is not a detail — a
    # bare Pod cannot be scaled to zero, so the stop is a delete, and
    # nothing recreates it afterwards. Somebody has to know that before the
    # window, not during it.
    BARE=$(jq -r '
      .items[]? | select((.metadata.ownerReferences // []) | length == 0)
      | . as $p | ($p.spec.volumes // [])[] | select(.persistentVolumeClaim)
      | "     \(.persistentVolumeClaim.claimName)  held by pod/\($p.metadata.name)"' \
      "${TP_RD:-/tmp}/tp-p.$$" 2>/dev/null | sort -u)
    [ -n "$BARE" ] && {
      echo "   *** BARE PODS — no controller owns these ***"
      echo "$BARE"
      echo "     Stopping one is a delete, and nothing brings it back."
    }

    # subPath is worth surfacing: the data lives in a subdirectory of the
    # volume, so anybody validating the destination at its root sees a
    # directory where they expected the application's files.
    # Only subPaths on volumes that are CLAIMS. A pod commonly has a dozen
    # emptyDir mounts with subPaths and none of them is being migrated;
    # listing them buries the one that is. On the first real run this printed
    # twelve irrelevant lines above the single line that mattered.
    SUBPATHS=$(jq -r '
      .items[]? | . as $p
      | [($p.spec.volumes // [])[] | select(.persistentVolumeClaim)
         | {name: .name, claim: .persistentVolumeClaim.claimName}] as $pvc
      | $p.spec.containers[]? | (.volumeMounts // [])[]
      | select(.subPath)
      | . as $m | ($pvc[] | select(.name == $m.name))
      | "     \(.claim) is mounted at subPath \($m.subPath)"' "${TP_RD:-/tmp}/tp-p.$$" 2>/dev/null | sort -u)
    [ -n "$SUBPATHS" ] && { echo "   mounted with a subPath:"; echo "$SUBPATHS"; }

    # one CSV row per claim. holder/ownerKind/fromTemplate/cutover thread
    # together data this loop already computed above (the workload/VCT read,
    # and the pod read just above) instead of leaving them empty.
    # pv and tridentBackend are the two genuinely new reads that finding
    # asked for; labels was sitting unused in the same PVC JSON already
    # fetched below. fsType and annotations: fsType comes from
    # $scfstype, same StorageClass-name lookup pattern as $sctbc above it;
    # annotations reads the same PVC JSON as labels, one line down.
    if tp_read "the claim detail of namespace $NS, so no CSV row was written for it" "${TP_RD:-/tmp}/tp-c.$$" $K get pvc -n "$NS" -o json; then
    jq -r --arg ns "$NS" \
      --slurpfile tpw "${TP_RD:-/tmp}/tp-w.$$" --slurpfile tpp "${TP_RD:-/tmp}/tp-p.$$" \
      --argjson sctbc "$TP_SC_TBC_MAP" --argjson scfstype "$TP_SC_FSTYPE_MAP" --arg scwhy "$TP_SC_WHY" '
      # Where a claim is held, and how it would be cut over — checked in
      # decreasing order of certainty, not decreasing importance:
      #  1) a StatefulSet volumeClaimTemplate, matched by the ordinal naming
      #     convention Kubernetes itself guarantees (<template>-<sts>-<n>) —
      #     the one case this can be CERTAIN about, hence fromTemplate=true;
      #  2) a Deployment/DaemonSet/plain-StatefulSet naming this claim
      #     directly in its own pod template — still the workload, not a
      #     guess;
      #  3) whatever Pod actually mounts it right now, one level up its own
      #     ownerReferences (a ReplicaSet, a Job, an operator CR, or nothing
      #     at all — a bare pod). cutover is deliberately "-" here rather
      #     than a guessed method: a kind this cannot classify may have no
      #     scale subresource at all.
      def claim_holder($claim; $workloads; $pods):
        ( [ $workloads[]? | select(.kind == "StatefulSet") | . as $w |
            ($w.spec.volumeClaimTemplates // [])[]? | .metadata.name as $vct |
            select($claim | test("^" + $vct + "-" + $w.metadata.name + "-[0-9]+$")) |
            {holder: ("StatefulSet/" + $w.metadata.name), ownerKind: "StatefulSet",
             fromTemplate: true, cutover: "PV-SWAP"} ]
        + [ $workloads[]? | select(((.spec.volumeClaimTemplates // []) | length) == 0) | . as $w |
            (($w.spec.template.spec.volumes // [])[]? |
             select(.persistentVolumeClaim.claimName == $claim)) |
            {holder: ($w.kind + "/" + $w.metadata.name), ownerKind: $w.kind,
             fromTemplate: false,
             cutover: (if $w.kind == "DaemonSet" then "scale-to-zero (every node)"
                       else "scale-to-zero" end)} ]
        + [ $pods[]? | . as $p |
            (($p.spec.volumes // [])[]? |
             select(.persistentVolumeClaim.claimName == $claim)) |
            (($p.metadata.ownerReferences // [])[0]) as $ref |
            if $ref == null then
              {holder: ("Pod/" + $p.metadata.name), ownerKind: "Pod",
               fromTemplate: false, cutover: "delete (bare pod, no controller)"}
            else
              {holder: ($ref.kind + "/" + $ref.name), ownerKind: $ref.kind,
               fromTemplate: false, cutover: "-"}
            end ]
        ) | first // {holder: "-", ownerKind: "-", fromTemplate: false, cutover: "-"};
      ($tpw[0].items // []) as $wl | ($tpp[0].items // []) as $pl |
      .items[]? | . as $c |
      claim_holder($c.metadata.name; $wl; $pl) as $h |
      [$ns, $c.metadata.name, ($c.spec.storageClassName // "-"),
       ($c.spec.volumeMode // "Filesystem"),
       (($c.spec.accessModes // []) | join("|")),
       ($c.status.capacity.storage // $c.spec.resources.requests.storage // "-"),
       $h.holder, $h.ownerKind, (if $h.fromTemplate then "true" else "false" end), $h.cutover,
       ( ([$pl[]? | select((.spec.volumes // [])[]?.persistentVolumeClaim.claimName == $c.metadata.name)
           | .metadata.name] | join("|")) as $podnames
         | if $podnames == "" then "-" else $podnames end ),
       ($c.spec.volumeName // "-"),
       ($sctbc[($c.spec.storageClassName // "")] // (if $scwhy != "" then $scwhy else "-" end)),
       ($scfstype[($c.spec.storageClassName // "")] // (if $scwhy != "" then $scwhy else "-" end)),
       ( (($c.metadata.labels // {}) | to_entries
           # Exact keys only keep their value. A label is free text.
           | map(if (.key | IN("app", "app.kubernetes.io/name", "app.kubernetes.io/instance",
                              "app.kubernetes.io/component", "app.kubernetes.io/part-of",
                              "app.kubernetes.io/managed-by", "app.kubernetes.io/version", "helm.sh/chart",
                              "trident-port.io/role", "trident-port.io/root-claim"))
                 then "\(.key)=\(.value)" else "\(.key)=<omitted>" end)
           | join("|")) as $lbls
         | if $lbls == "" then "-" else $lbls end ),
       ( (($c.metadata.annotations // {}) | to_entries
           | map(select(.key != "kubectl.kubernetes.io/last-applied-configuration")
             # Exact keys, never a prefix: any key can be written under a domain.
             | if (.key | IN("backup.velero.io/backup-volumes", "volume.kubernetes.io/storage-provisioner",
                             "volume.beta.kubernetes.io/storage-provisioner", "volume.kubernetes.io/selected-node",
                             "pv.kubernetes.io/bind-completed", "pv.kubernetes.io/bound-by-controller",
                             "meta.helm.sh/release-name", "meta.helm.sh/release-namespace",
                             "argocd.argoproj.io/tracking-id", "cdi.kubevirt.io/storage.contentType",
                             "trident.netapp.io/reclaimPolicy", "trident.netapp.io/snapshotPolicy",
                             "trident.netapp.io/unixPermissions", "trident.netapp.io/exportPolicy",
                             "trident.netapp.io/cloneFromPVC"))
               then "\(.key)=\(.value | tostring | gsub("[\r\n]+"; " "))"
               else "\(.key)=<omitted>" end)
           | join("|")) as $annos
         | if $annos == "" then "-" else $annos end ),
       # The last eight columns (who manages the claim, and its route) are filled in
       # by the inventory step below, which reads the owners. Until then, and if
       # that step cannot run, they say so: never empty, never "none".
       "unknown", "unknown", "unknown", "unknown", "unknown", "unknown", "unknown", "unknown",
       "unknown", "unknown", "unknown", "unknown", "unknown",
       "unknown", "unknown", "unknown", "unknown", "unknown", "unknown", "unknown", "unknown", "unknown",
       "unknown", "unknown", "unknown", "unknown", "unknown"
      ] | @csv' "${TP_RD:-/tmp}/tp-c.$$" >> "$CSV" 2>/dev/null
    fi
    rm -f "${TP_RD:-/tmp}/tp-w.$$" "${TP_RD:-/tmp}/tp-p.$$" "${TP_RD:-/tmp}/tp-c.$$"
  fi

  # Leftovers from an earlier attempt: a -tp-dest claim means a run started
  # and did not finish, and discovery excludes them as sources.
  LEFT=0
  if tp_read "the claims of namespace $NS (leftover check)" "$TP_RD/tp-left.$TP_RUN" $K get pvc -n "$NS" --no-headers; then
    LEFT=$(grep -c -- '-tp-dest' "$TP_RD/tp-left.$TP_RUN" || true)
  fi
  rm -f "$TP_RD/tp-left.$TP_RUN"
  [ "${LEFT:-0}" != "0" ] && echo "   *** ${LEFT} leftover -tp-dest claim(s) from an unfinished run ***"
done

# ============================================================================
sec "D. WHAT WOULD FIGHT BACK"

echo "-- GitOps --"
tp_read "the Argo CD Application list" "$TP_RD/tp-argo.$TP_RUN" $K get applications.argoproj.io -A -o json
case $? in
  0) if $HAVE_JQ; then
       # Only what is used: automated, prune, selfHeal and known sync options.
       # The policy object carries the labels and annotations of the namespace.
       jq -r '.items[]? | (.spec.syncPolicy // {}) as $p
  | "   \(.metadata.namespace)/\(.metadata.name)  dest=\(.spec.destination.namespace)  sync=" +
    (if $p.automated != null
     then "automated prune=\($p.automated.prune == true) selfHeal=\($p.automated.selfHeal == true)"
     else "manual" end) +
    ([($p.syncOptions // [])[] | select(IN("CreateNamespace=true", "PruneLast=true", "ApplyOutOfSyncOnly=true",
        "ServerSideApply=true", "Replace=true", "RespectIgnoreDifferences=true", "FailOnSharedResource=true",
        "Validate=false", "SkipDryRunOnMissingResource=true", "Prune=false", "Delete=false",
        "PrunePropagationPolicy=foreground", "PrunePropagationPolicy=background", "PrunePropagationPolicy=orphan"))]
     | if length > 0 then " options=" + join(",") else "" end)' "$TP_RD/tp-argo.$TP_RUN" 2>/dev/null \
         || { tp_note_unread "the Argo CD Application list" "jq could not parse it"; echo "   unknown: the Argo CD Application list could not be parsed."; }
     else tp_only argo < "$TP_RD/tp-argo.$TP_RUN"; fi ;;
  2) echo "   no Argo CD" ;;
esac
rm -f "$TP_RD/tp-argo.$TP_RUN"
tp_flux_list
echo "   'automated: {}' — an EMPTY dict — IS auto-sync. The key is the"
echo "   switch, not its contents, and it prints as sync=automated."
echo
tp_argo_probe

echo
echo "-- Anything that owns or re-creates a claim (provisioner-agnostic) --"
echo "   It does not matter whether it is a database operator, a KubeVirt VM,"
echo "   a Harvester VM or something never seen before. What matters is that"
echo "   a controller references the claim and will put back what is changed."
TP_SWEEP_RES=""; TP_SWEEP_BAD=""
if tp_read "the list of resource types (for the sweep of controllers that reference a claim)" "$TP_RD/tp-apires.$TP_RUN" $K api-resources --namespaced=true --verbs=list -o name; then
  TP_SWEEP_RES=$(cat "$TP_RD/tp-apires.$TP_RUN")
fi
rm -f "$TP_RD/tp-apires.$TP_RUN"
for R in $(printf '%s\n' "$TP_SWEEP_RES" \
           | grep -vE '^(pods|events|endpoints|configmaps|secrets|serviceaccounts|services|controllerrevisions\.apps|endpointslices\.discovery\.k8s\.io|leases\.coordination\.k8s\.io|persistentvolumeclaims|replicasets\.apps|deployments\.apps|statefulsets\.apps|daemonsets\.apps)$'); do
  TP_SWEEP_GOT=1
  if $K get "$R" -A -o json >"$TP_RD/tp-sweep.$TP_RUN" 2>"$TP_RD/tp-sweep-err.$TP_RUN"; then
    TP_SWEEP_GOT=0
  elif ! grep -qiE "doesn't have a resource type|could not find the requested resource|no matches for kind" "$TP_RD/tp-sweep-err.$TP_RUN"; then
    TP_SWEEP_BAD="$TP_SWEEP_BAD $R"
  fi
  if [ "$TP_SWEEP_GOT" -eq 0 ]; then
    HITS=$(grep -oE '"(claimName|persistentVolumeClaimName)": *"[^"]+"' "$TP_RD/tp-sweep.$TP_RUN" | sort -u | head -6)
    [ -n "$HITS" ] && echo "   $R -> $(echo "$HITS" | tr '\n' ' ')"
  fi
  rm -f "$TP_RD/tp-sweep.$TP_RUN" "$TP_RD/tp-sweep-err.$TP_RUN"
done
if [ -n "$TP_SWEEP_BAD" ]; then
  _n=$(printf '%s\n' $TP_SWEEP_BAD | grep -c .)
  echo "   unknown: $_n types could not be read: $(printf '%s\n' $TP_SWEEP_BAD | head -12 | paste -sd, -)$([ "$_n" -gt 12 ] && echo ', ...')"
  echo "   Whether one of them references a claim is not known. --print-clusterrole grants them."
  tp_note_unread "the sweep for controllers that reference a claim" "$_n types could not be read"
fi
echo "   (the migration's own migrate-*/validate-* Jobs appear here if a run"
echo "    has already happened; they are not a finding)"

echo
echo "-- Virtual machine disks --"
# The sweep above finds a VM's claim like any other controller's. This names
# them, because the CUTOVER is a different procedure: a VM disk is a
# DataVolume, and CDI re-imports over a claim you have just swapped unless
# the populatedFor annotation is right. Stop the VM, delete the DataVolume
# with --cascade=orphan, recreate the claim — in that order. None of that
# looks like scaling a Deployment, so a VM found late is a wave replanned.
TP_VMCRD_RC=0
TP_RD_QUIET=1 tp_read "the VirtualMachine CRD" "$TP_RD/tp-vmcrd.$TP_RUN" $K get crd virtualmachines.kubevirt.io || TP_VMCRD_RC=$?
rm -f "$TP_RD/tp-vmcrd.$TP_RUN"
# The CRD may be forbidden while the machines are listable.
if [ "$TP_VMCRD_RC" -eq 1 ] && $K get vm -A --no-headers >/dev/null 2>&1; then TP_VMCRD_RC=0; fi
if [ "$TP_VMCRD_RC" -eq 1 ]; then
  echo "   unknown: whether KubeVirt is installed, because its CRD could not be read ($(tail -n 1 "$TP_UNREAD_LOG" | cut -f2))."
elif [ "$TP_VMCRD_RC" -eq 0 ]; then
  # The state is status.printableStatus (Running, Stopped, Paused, Migrating...)
  # and not spec.running: a VM driven by spec.runStrategy, which is what
  # OpenShift Virtualization writes, has no spec.running and printed <none>.
  # A VM whose status is absent says "unknown" — an empty field is not a state.
  VMS=""; TP_VMS_OK=true
  if tp_read "the VirtualMachine list" "$TP_RD/tp-vms.$TP_RUN" $K get vm -A --no-headers -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,STATUS:.status.printableStatus; then
    VMS=$(sed -E 's/<none>[[:space:]]*$/unknown/' "$TP_RD/tp-vms.$TP_RUN")
  else
    TP_VMS_OK=false
  fi
  rm -f "$TP_RD/tp-vms.$TP_RUN"
  if ! $TP_VMS_OK; then
    :
  elif [ -n "$VMS" ]; then
    echo "$VMS" | sed 's/^/   /'
    echo "   Each of these is its own cutover procedure. Confirm whether"
    echo "   their disks are DataVolumes (CDI) or plain claims."
  else
    echo "   KubeVirt is installed and no VirtualMachine exists"
  fi
else
  echo "   no KubeVirt. Ask anyway whether VMs run anywhere else — Harvester,"
  echo "   OpenShift Virtualization on another cluster — because their disks"
  echo "   may be served by the same array."
fi

echo
echo "-- Holders that are not running right now, cluster-wide --"
# Section C prints these per namespace, and prints nothing when a namespace
# has none. Across 150 namespaces that silence is unreadable: it looks
# identical to not having looked. So state the cluster-wide count once.
if $HAVE_JQ; then
  TP_SCHED_OK=true
  tp_read "the CronJob and Job list (cluster-wide)" "$TP_RD/tp-sched.$TP_RUN" $K get cronjob,job -A -o json || TP_SCHED_OK=false
  SCHED_ALL=$(jq -r '
    [.items[]? | . as $w
     | ((.spec.jobTemplate.spec.template.spec.volumes // [])
        + (.spec.template.spec.volumes // []))[]
     | select(.persistentVolumeClaim)
     | "\($w.metadata.namespace)/\($w.kind)/\($w.metadata.name)"] | unique | .[]' "$TP_RD/tp-sched.$TP_RUN" 2>/dev/null)
  rm -f "$TP_RD/tp-sched.$TP_RUN"
  if ! $TP_SCHED_OK; then
    echo "   NOT CHECKED. Do not read this as 'none'."
  elif [ -n "$SCHED_ALL" ]; then
    echo "$SCHED_ALL" | sed 's/^/   /'
    echo "   Suspend these before the window. A CronJob that fires during the"
    echo "   copy takes the claim from under it, and between firings there is"
    echo "   no pod, so nothing else in this report would show it."
  else
    echo "   none — no CronJob or Job anywhere in this cluster holds a claim."
    echo "   Checked, not skipped: this is the commonest and best answer."
  fi
else
  echo "   NOT CHECKED — needs jq. Do not read this as 'none'."
fi

echo
TP_OPERATORS_TSV=""
echo "-- OPERATORS: what owns the workloads, and is there a stop for it --"
# The detection is tp_operator_owners, defined at the top of this file: an
# ownerReference, and where there is none the label conventions the product's
# own registry records, with the custom resource confirmed to exist.
if $HAVE_JQ; then
  FOUND=""; UNCLAIMED_ALL=""; TP_OWNERS_UNREAD=""
  TP_D_NAMESPACES=$NAMESPACES
  if ${TP_ONE_PASS:-false} && printf '%s\n' $NAMESPACES | TP_UNREAD_LOG="$TP_UNREAD_LOG" TP_OUR_OWN_KIND="$TP_OUR_OWN_KIND" \
      TP_OUR_OWN_GROUP="$TP_OUR_OWN_GROUP" TP_OWNERSHIP_CONVENTIONS="$TP_OWNERSHIP_CONVENTIONS" \
      python3 -I "${TP_NS_FILE:-}" owners "$TP_RD_DIR"; then
    TP_D_NAMESPACES=""
    FOUND=$(cat "$TP_RD_DIR/tp-owners-found"); [ -n "$FOUND" ] && FOUND="$FOUND"$'\n'
    UNCLAIMED_ALL=$(cat "$TP_RD_DIR/tp-owners-unclaimed"); [ -n "$UNCLAIMED_ALL" ] && UNCLAIMED_ALL="$UNCLAIMED_ALL"$'\n'
    TP_OWNERS_UNREAD=$(cat "$TP_RD_DIR/tp-owners-unread"); [ -n "$TP_OWNERS_UNREAD" ] && TP_OWNERS_UNREAD="$TP_OWNERS_UNREAD"$'\n'
  fi
  for NS in $TP_D_NAMESPACES; do
    [ -z "$NS" ] && continue
    OWNERS=$(tp_operator_owners "$NS" | awk -v ns="$NS" -F'\t' \
             '{printf "%s\t%s\t%s\t%s\n", ns, $1, $2, $3}')
    TP_OWN_WHY=$(tp_owners_why "$NS")
    [ -n "$TP_OWN_WHY" ] && TP_OWNERS_UNREAD="$TP_OWNERS_UNREAD   $NS: $TP_OWN_WHY"$'\n'
    [ -n "$OWNERS" ] && FOUND="$FOUND$OWNERS"$'\n'
    # And the operators that own only workloads with no claim, so the report
    # can say what it left out instead of leaving the reader to wonder.
    NOCLAIM=$(tp_operator_owners "$NS" "" unclaimed | awk -v ns="$NS" -F'\t' \
              '$3 != "ours" {printf "%s\t%s\t%s\n", ns, $1, $2}')
    [ -n "$NOCLAIM" ] && UNCLAIMED_ALL="$UNCLAIMED_ALL$NOCLAIM"$'\n'
  done
  OURS=$(echo "$FOUND" | awk -F'\t' '$4 == "ours"' | sort -u)
  THEIRS=$(echo "$FOUND" | grep -v '^$' | awk -F'\t' '$4 != "ours"' | sort -u)
  # AND CAN IT BE STOPPED. Naming the operator is half the question, and it is
  # the half that reads as the whole one. "There is a CrdbCluster here" and
  # "this application can be taken down cleanly" are different sentences, and
  # the report only ever printed the first: a `CrdbCluster`
  # was listed as KNOWN, and CockroachDB's CRD declares `minimum: 3`, so there
  # is no patch that stops it at all. A migration of that namespace ended
  # `could-not-stop` with `copied=0` nine minutes in.
  #
  # Eleven of the registry's thirty-six kinds are like that, and which eleven
  # is recorded in the product and was never asked here. A namespace whose
  # operator refuses zero is a namespace where the copy may run against a LIVE
  # database — which is where everything section G says about flushing, and
  # about engines that keep their data in memory, stops being theoretical.
  #
  # `others` is how many OTHER namespaces hold this same kind. It is evidence
  # and not proof — an operator can serve a namespace it has no custom
  # resource in — but where it is above zero, holding the controller down
  # suspends reconciliation for somebody who was never asked.
  TP_OPERATORS_TSV=$(echo "$THEIRS" | awk -F'\t' 'BEGIN { OFS = "\t" }
      NF { line[++n] = $0; kind[n] = $2; if (!(($2, $1) in seen)) { seen[$2, $1] = 1; spaces[$2]++ } }
      END { for (i = 1; i <= n; i++) print line[i], spaces[kind[i]] - 1 }' \
    | while IFS=$'\t' read -r NS KIND NAME HOW OTHER_N; do
    [ -n "$KIND" ] || continue
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$NS" "$KIND" "$NAME" "$HOW" \
      "$(tp_stop_strategy "$KIND" "${OTHER_N:-0}")" "${OTHER_N:-0}"
  done)
  if [ -n "$TP_OWNERS_UNREAD" ]; then
    echo "   unknown: the operators of these namespaces could not be worked out, so a namespace"
    echo "   missing from the list below is not known to be operator-free:"
    printf '%s' "$TP_OWNERS_UNREAD"
    echo
  fi
  if [ -n "${TP_NS_UNREAD:-}" ]; then
    echo "   unknown: which workloads hold a claim, what owns them and how each has to be"
    echo "   stopped, because the claim list could not be read ($TP_NS_UNREAD)."
  elif [ -z "$THEIRS" ] && [ -n "$TP_OWNERS_UNREAD" ]; then
    echo "   unknown: whether the namespaces that could not be read hold an operator. The others have none."
  elif [ -z "$THEIRS" ]; then
    echo "   none — every workload holding a claim is a plain Deployment,"
    echo "   StatefulSet or DaemonSet, so stopping is a scale to zero."
  else
    echo "$TP_OPERATORS_TSV" | while IFS=$'\t' read -r NS KIND NAME HOW STRAT OTHER_N; do
      [ -n "$KIND" ] || continue
      if echo "$KIND" | grep -qE "^($TP_KNOWN_OPERATORS)$"; then
        printf '   %-14s %s/%s   KNOWN — this kind has a tested stop\n' "$NS" "$KIND" "$NAME"
      elif echo "$KIND" | grep -qE "^($TP_REGISTRY_OPERATORS)$"; then
        # THREE ANSWERS, and this used to print two. The product's registry
        # knows far more kinds than have been installed and run, and a kind
        # the registry knows was called "not in the catalogue" on the line
        # above its own stop recipe.
        printf '   %-14s %s/%s   IN THE PRODUCT REGISTRY — its stop is not confirmed\n' "$NS" "$KIND" "$NAME"
        echo "                  The product knows this kind and how to stop it, but that"
        echo "                  stop has not been confirmed on a running cluster."
        echo "                  Confirm it on their cluster before the window."
      else
        printf '   %-14s %s/%s   *** NOT IN THE PRODUCT CATALOGUE ***\n' "$NS" "$KIND" "$NAME"
        echo "                  The stop has not been studied for this kind."
        echo "                  Check it on their cluster before the window."
      fi
      # THE TWO REASONS ARE NOT THE SAME SENTENCE, and the report used to be
      # able to say only one of them. "Its CRD forbids zero" is a fact about
      # the operator, checkable, and nothing will ever change it. "Nobody has
      # studied this kind" is a fact about the product, and the answer to it is an
      # afternoon's work before the window rather than a different procedure
      # for ever. They end in the same place — hold the controller, scale the
      # workload — and a customer is owed the distinction.
      case "$STRAT" in
        via-cr)
          echo "                  STOP: patch its custom resource to zero. The"
          echo "                  operator takes its own pods down and puts them"
          echo "                  back when it is restored." ;;
        hold-operator|needs-agreement)
          if echo "$KIND" | grep -qE "^($TP_REFUSES_ZERO)$"; then
            echo "                  *** ITS CUSTOM RESOURCE REFUSES ZERO ***"
            echo "                  Its CRD declares a minimum above zero, so"
            echo "                  there is no patch that stops it."
            case "$KIND" in
              CrdbCluster|crdbcluster)
                echo "                  Measured: CockroachDB's declares minimum 3." ;;
              KafkaNodePool|kafkanodepool)
                echo "                  $KIND belongs to the Strimzi Kafka operator." ;;
              *)
                echo "                  $KIND is one of the kinds the product records as"
                echo "                  refusing zero." ;;
            esac
          else
            echo "                  *** NO STOP KNOWN FOR THIS KIND ***"
            echo "                  Nothing here knows which field its custom"
            echo "                  resource counts replicas in, and guessing is"
            echo "                  how a patch is accepted, pruned in silence"
            echo "                  and reported as a success."
          fi
          echo "                  Either way the stop is: hold the CONTROLLER"
          echo "                  down, then scale the workload underneath it. A"
          echo "                  different and longer procedure, which needs the"
          echo "                  operator's own namespace — and where it cannot"
          echo "                  be arranged the copy runs HOT."
          if [ "$STRAT" = "needs-agreement" ]; then
            echo "                  *** AND IT CANNOT BE HELD FROM HERE ***"
            printf '                  This kind also appears in %s other namespace(s).\n' "$OTHER_N"
            echo "                  Holding the controller suspends reconciliation"
            echo "                  there for the length of the window: their pods"
            echo "                  keep running, but nothing fails over, rotates"
            echo "                  a certificate or runs a backup until it is"
            echo "                  released. Somebody who owns those namespaces"
            echo "                  has to agree to that."
          fi ;;
      esac
      case "$HOW" in
        *"no ownerReference"*)
          echo "                  NO ownerReference — this operator manages the"
          echo "                  workload without owning it, so nothing above"
          echo "                  says so. Found by its own label convention and"
          echo "                  confirmed against the custom resource." ;;
      esac
    done
    echo
    echo "   Scaling what an operator owns achieves nothing — it reconciles the"
    echo "   replicas back in seconds. The stop goes through the custom resource"
    echo "   named above."
  fi
  NOT_LISTED=$(printf '%s' "$UNCLAIMED_ALL" | grep -v '^$' | sort -u \
               | TP_THEIRS="$THEIRS" awk -F'\t' 'BEGIN {n = split(ENVIRON["TP_THEIRS"], a, "\n"); for (i = 1; i <= n; i++) {split(a[i], f, "\t"); seen[f[1] "\t" f[2] "\t" f[3]] = 1}} !(($1 "\t" $2 "\t" $3) in seen)')
  if [ -n "$NOT_LISTED" ]; then
    echo
    echo "   These operators own workloads that hold no claim, so they are not"
    echo "   listed above. Stopping them frees no data:"
    echo "$NOT_LISTED" | awk -F'\t' '{printf "     %-14s %s/%s\n", $1, $2, $3}'
  fi
  [ -n "$OURS" ] && {
    echo
    echo "   (Trident Port's own TridentPort resource is installed here and is"
    echo "    not listed above. It belongs to the product, holds no other workload,"
    echo "    and listing it would ask for its stop to be validated.)"
  }
fi

echo
echo "-- PodSecurity, which can refuse a root container on its own --"
if tp_read "the namespace list (PodSecurity labels)" "$TP_RD/tp-psa.$TP_RUN" $K get ns -o custom-columns=NAME:.metadata.name,ENFORCE:.metadata.labels.pod-security\\.kubernetes\\.io/enforce --no-headers; then
  TP_PSA=$(grep -vE '<none>$' "$TP_RD/tp-psa.$TP_RUN")
  if [ -n "$TP_PSA" ]; then printf '%s\n' "$TP_PSA" | sed 's/^/   /'
  else echo "   none set"; fi
fi
rm -f "$TP_RD/tp-psa.$TP_RUN"

if [ "${TP_CLI:-$K}" = "oc" ]; then
  echo
  echo "-- OpenShift SCC (per namespace, for the default ServiceAccount) --"
  for NS in $NAMESPACES; do
    [ -z "$NS" ] && continue
    printf '   %-24s anyuid=%s\n' "$NS" \
      "$(oc auth can-i use scc/anyuid --as=system:serviceaccount:$NS:default -n $NS 2>/dev/null)"
  done
  echo "   The copy runs as uid 0 so file ownership survives it. restricted-v2"
  echo "   forbids that and the pod is NEVER CREATED. Fix with anyuid, not"
  echo "   privileged: the copy needs to BE root, not to escape the container."
  echo "   Block<->Filesystem conversions need SYS_ADMIN as well, which anyuid"
  echo "   does NOT grant — that is what trident-port-nfs-import is for. Trident"
  echo "   Port binds it itself when its chart installed it and"
  echo "   openshift.copyNfsScc.useForAllCopies is on. Otherwise bind it by hand."
fi

# ============================================================================
sec "E. TOTALS — what the destination has to be sized against"

TP_PVC_ALL="$TP_RD/tp-allpvc.$TP_RUN"; TP_PVC_ALL_OK=false
$HAVE_JQ && tp_read "the claim list (cluster-wide totals)" "$TP_PVC_ALL" $K get pvc -A -o json && TP_PVC_ALL_OK=true
if $HAVE_JQ && ! $TP_PVC_ALL_OK; then
  echo "   The totals below were not computed. A total of 0 would be a statement about the cluster, and this is not one."
elif $HAVE_JQ; then
  # Copies left by this product or by a backup tool, that nothing uses, are
  # not data to migrate: they are counted apart. A claim that a pod, a
  # template or a virtual machine names is live data whatever its labels say.
  TP_REFS="$TP_RD/tp-refs.$TP_RUN"; TP_REFS_OK=true
  : > "$TP_REFS"
  if tp_read "the claim names used by pods and workloads" "$TP_RD/tp-ref1.$TP_RUN" $K get pods,deploy,sts -A -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.spec.volumes[*].persistentVolumeClaim.claimName}{" "}{.spec.template.spec.volumes[*].persistentVolumeClaim.claimName}{"\n"}{end}'; then
    cat "$TP_RD/tp-ref1.$TP_RUN" >> "$TP_REFS"
  else TP_REFS_OK=false; fi
  TP_RD_QUIET=1 tp_read "the claim names used by virtual machines" "$TP_RD/tp-ref2.$TP_RUN" $K get vm,vmi -A -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.spec.template.spec.volumes[*].persistentVolumeClaim.claimName}{" "}{.spec.template.spec.volumes[*].dataVolume.name}{" "}{.spec.volumes[*].persistentVolumeClaim.claimName}{" "}{.spec.volumes[*].dataVolume.name}{"\n"}{end}'
  [ $? -eq 1 ] && TP_REFS_OK=false
  cat "$TP_RD/tp-ref2.$TP_RUN" >> "$TP_REFS" 2>/dev/null
  TP_REFS_JSON=$(jq -Rn '[inputs | split(" ") | map(select(. != "")) | select(length > 1) | .[0] as $n | .[1:][] | "\($n)/\(.)"] | unique' < "$TP_REFS" 2>/dev/null)
  [ -n "$TP_REFS_JSON" ] || TP_REFS_JSON='[]'
  $TP_REFS_OK || echo "   unknown: which claims are in use, so copies of earlier runs stay inside the totals."
  jq --argjson refs "$TP_REFS_JSON" --argjson ok "$TP_REFS_OK" --arg suffix "${DEST_SUFFIX:--tp-dest}" '
    .items |= map(
      . as $c | "\($c.metadata.namespace)/\($c.metadata.name)" as $k
      | .tpCopy = ($ok and (($refs | index($k)) == null) and
          ((($c.metadata.labels // {})["trident-port.io/role"] == "destination")
           or ($c.metadata.name | endswith($suffix))
           or ($c.metadata.name | test("-tp-back(-[0-9a-z]+)?$"))
           or (($c.metadata.labels // {})["app.kubernetes.io/created-by"] == "volsync")
           or ([($c.metadata.ownerReferences // [])[] | .kind] | any(. == "ReplicationSource" or . == "ReplicationDestination" or . == "DataUpload" or . == "DataDownload")))))' \
    "$TP_PVC_ALL" > "$TP_PVC_ALL.marked" 2>/dev/null && mv "$TP_PVC_ALL.marked" "$TP_PVC_ALL"
  # This product's own claim, by its Helm release and its chart or name label.
  jq '.items |= map(. as $c | (($c.metadata.labels // {})) as $l
      | .tpOwn = ((($l["app.kubernetes.io/name"] == "trident-port") or (($l["helm.sh/chart"] // "") | test("^trident-port-[0-9]")))
          and (($l["app.kubernetes.io/managed-by"] == "Helm") or (($c.metadata.annotations // {})["meta.helm.sh/release-name"] != null))
          and ($l["trident-port.io/role"] == null)))' "$TP_PVC_ALL" > "$TP_PVC_ALL.own" 2>/dev/null && mv "$TP_PVC_ALL.own" "$TP_PVC_ALL"
  jq -r '
    ([.items[]? | select(.tpCopy == true)] | length) as $copies
    | ([.items[]? | select(.tpOwn == true)] | length) as $own
    | [.items[]? | select(.tpCopy != true and .tpOwn != true) | {
       sc: (.spec.storageClassName // "-"),
       mode: (.spec.volumeMode // "Filesystem"),
       rwx: (((.spec.accessModes // []) | index("ReadWriteMany")) != null),
       bound: (.status.phase == "Bound"),
       bytes: ((.status.capacity.storage // .spec.resources.requests.storage // "0")
               | capture("(?<n>[0-9.]+)(?<u>[A-Za-z]*)")
               | (.n | tonumber) * (
                   if   .u == "Ki" then 1024 elif .u == "Mi" then 1048576
                   elif .u == "Gi" then 1073741824 elif .u == "Ti" then 1099511627776
                   elif .u == "K"  then 1000 elif .u == "M" then 1000000
                   elif .u == "G"  then 1000000000 elif .u == "T" then 1000000000000
                   else 1 end))
     }] as $all
    | ($all | map(select(.bound))) as $real
    | ($all | map(select(.bound | not))) as $unbound
    | "   claims                \($all | length)"
    , (if $own > 0 then "   Trident Port itself: \($own) claim(s), not migrated and NOT counted here" else empty end)
    , (if $copies > 0 then "   copies of this product or of backup tools: \($copies) claim(s), listed apart and NOT counted here" else empty end)
    , "   of those, BOUND       \($real | length)   <- only these can migrate"
      + (if ($unbound | length) > 0
         then "\n   NEVER BOUND           \($unbound | length)   *** no PV, no data, nothing to copy ***"
         else "" end)
    , "   total provisioned     \(($real | map(.bytes) | add // 0) / 1073741824 | floor) GiB   (bound only)"
    , "   largest single claim  \(($real | map(.bytes) | max // 0) / 1073741824 | floor) GiB"
    , "   raw block claims      \($real | map(select(.mode == "Block")) | length)   (dd over the whole device)"
    , "   RWX Filesystem claims \($real | map(select(.rwx and .mode != "Block")) | length)   (needs a NAS destination)"
    , "   RWX Block claims      \($real | map(select(.rwx and .mode == "Block")) | length)   (needs a SAN destination)"
    , ""
    , "   by source StorageClass:"
    , ($all | group_by(.sc)[] |
        "     \(.[0].sc)  claims=\(length)  \((map(select(.bound)) | map(.bytes) | add // 0) / 1073741824 | floor) GiB"
        + "  block=\(map(select(.bound and .mode == "Block")) | length)"
        + "  rwx=\(map(select(.bound and .rwx)) | length)"
        + (if (map(select(.bound | not)) | length) > 0
           then "  UNBOUND=\(map(select(.bound | not)) | length)" else "" end))
    , ($all | group_by(.sc)
       | map(select((map(select(.bound)) | length) == 0)) as $dead
       | if ($dead | length) > 0 then
           (["", "   *** THESE STORAGECLASSES PROVISION NOTHING ***"]
            + ($dead | map("     \(.[0].sc)  —  \(length) claim(s), not one ever bound"))
            + ["     A class every claim is Pending on has no working backend",
               "     behind it. Whatever it was meant to serve is not being",
               "     served today — a finding about their CURRENT estate,",
               "     before anyone migrates anything."]) | .[]
         else empty end)' 2>/dev/null < "$TP_PVC_ALL" || { tp_note_unread "the claim totals" "jq could not parse the claim list"; echo "   unknown: the claim list could not be parsed, so no totals are given."; }
else
  echo "   (needs jq)"
fi

# Kept for section F, which is the only place that knows how big the
# destination is. Two true numbers in two different sections is not an
# answer to "does it fit" — somebody has to notice, and in front of a
# customer nobody does.
TP_BOUND_BYTES=0
if $HAVE_JQ && $TP_PVC_ALL_OK; then
  TP_BOUND_BYTES=$(jq -r '
    [.items[]? | select(.status.phase == "Bound" and .tpCopy != true and .tpOwn != true)
     | ((.status.capacity.storage // "0")
        | capture("(?<n>[0-9.]+)(?<u>[A-Za-z]*)")
        | (.n | tonumber) * (
            if   .u == "Ki" then 1024 elif .u == "Mi" then 1048576
            elif .u == "Gi" then 1073741824 elif .u == "Ti" then 1099511627776
            elif .u == "K"  then 1000 elif .u == "M" then 1000000
            elif .u == "G"  then 1000000000 elif .u == "T" then 1000000000000
            else 1 end))] | add // 0 | floor' 2>/dev/null < "$TP_PVC_ALL")
  [ -n "$TP_BOUND_BYTES" ] || TP_BOUND_BYTES=0
fi

echo
echo "   WHAT THIS DECIDES ABOUT THE DESTINATION:"
echo "     RWX Filesystem     -> a NAS backend"
echo "     RWX Block          -> a SAN backend: a raw device shared by nodes (VM disks)"
echo "     any Block claim    -> a SAN backend, or the shape changes on arrival"
echo "     total provisioned  -> the aggregate has to hold it, plus snapshot"
echo "                           reserve if SnapMirror is used"
echo "     largest claim      -> no FlexVol can be smaller than its biggest"
echo "                           tenant"
echo "     storagePrefix      -> the new backend needs one not already in use"
echo "                           (see the prefixes in section B)"

# ============================================================================
sec "F. THE ARRAY"

# WHAT TRIDENT ALREADY KNOWS, ASKED OF THE CLUSTER AND NOT OF THE ARRAY.
#
# This section used to be all-or-nothing on ONTAP credentials: without them
# it printed "NOT COLLECTED" and a list of five things to go and ask someone
# for. Most of that list does not need the array at all — Trident records the
# backend it provisions through and the pool every volume landed on, and the
# person running a pre-assessment has a kubeconfig by definition and the
# array password usually not.
#
# So the cluster-derived half runs ALWAYS, and only the things that genuinely
# live on the filer are deferred. `tridentctl` is used when it is there and
# the CRs when it is not: both are reads of the same records.
echo "-- What Trident records, without asking the array --"
# TWO DIFFERENT REASONS A RECORD CAN BE MISSING, and one message used to cover
# both. These reads pipe kubectl into python3, and under `pipefail` a kubectl
# that failed (no Trident resource type, no permission) made the pipeline fail
# even though python3 was there and had just printed its own line, so the
# report said "no python3 here". Now python3 is asked for first, and a failed
# read is a failed read.
TP_HAVE_PY=true
command -v python3 >/dev/null 2>&1 || TP_HAVE_PY=false
if ! $TP_HAVE_PY; then
  echo "   NOT CHECKED — python3 is not installed here, so Trident's backend and volume records"
  echo "   were not read. What is missing below is unknown and not zero. To read them, run this"
  echo "   from a machine that has python3, with ONTAP_MGMT_LIF and ONTAP_USER set for the array."
else
TP_REC=$($K -n "${TRIDENT_NS:-trident}" get tridentbackend -o json 2>/dev/null)
printf '%s' "$TP_REC" | python3 -c '
import sys, json
try:
    items = json.load(sys.stdin).get("items", [])
except Exception:
    items = []
if not items:
    print("   no TridentBackend records readable here")
for b in items:
    cfg = b.get("config", {}) or {}
    cfg = cfg.get("ontap_config") or cfg
    bits = []
    for key, label in (("storageDriverName", ""), ("svm", "svm="),
                       ("managementLIF", "mgmt="), ("dataLIF", "data="),
                       ("storagePrefix", "prefix=")):
        val = cfg.get(key)
        if val:
            bits.append("{}{}".format(label, val))
    print("   {:22s} {}".format(b.get("backendName", "?"), "  ".join(bits)))
' 2>/dev/null || echo "   unknown: python3 could not read the TridentBackend records."
fi

echo "-- Provisioned per pool, from Trident's own volume records --"
echo "   (free space is NOT here: Trident stores what it created, not what"
echo "    the aggregate has left. That one number still needs the array.)"
if ! $TP_HAVE_PY; then
  echo "   NOT CHECKED — see the python3 line above."
else
TP_REC=$($K -n "${TRIDENT_NS:-trident}" get tridentvolume -o json 2>/dev/null)
printf '%s' "$TP_REC" | python3 -c '
import sys, json
try:
    items = json.load(sys.stdin).get("items", [])
except Exception:
    items = []
pools = {}
flexvols = {}
unknown = []
for v in items:
    cfg = v.get("config", {}) or {}
    pool = v.get("pool") or "?"
    try:
        size = int(cfg.get("size") or 0)
    except (TypeError, ValueError):
        size = 0
    got = pools.setdefault(pool, [0, 0])
    got[0] += 1
    got[1] += size
    internal = cfg.get("internalName") or ""
    # A qtree is <flexvol>/<qtree>; a LUN is /vol/<flexvol>/<lun>. Anything
    # else IS the FlexVol. Which one a claim is decides who else a
    # SnapMirror break would stop.
    # WHETHER THE FLEXVOL IS KNOWABLE FROM HERE DEPENDS ON THE DRIVER, and
    # getting this wrong is not a cosmetic error.
    #
    # For ontap-nas and ontap-san the internalName IS the FlexVol, so those
    # claims genuinely move alone. For the ECONOMY drivers it is the qtree
    # or LUN name and the containing FlexVol is recorded NOWHERE in
    # Kubernetes: a qtree volume
    # carries internalName=sm_pvc_045... and accessInformation.nfsPath
    # =/sm_pvc_045..., and no field anywhere names the volume it sits in.
    #
    # The first version of this grouped by "the bit before the slash", found
    # no slashes, and printed "no FlexVol holds more than one claim" about a
    # cluster whose qtree pool held seven. Under SnapMirror that sentence is
    # how a namespace nobody asked about gets stopped.
    if internal.startswith("/vol/"):
        parts = internal.split("/")
        flexvol = parts[2] if len(parts) > 2 else ""
    elif "/" in internal:
        flexvol = internal.split("/", 1)[0]
    else:
        flexvol = ""          # unknown from here, NOT "it is its own volume"
    if flexvol:
        flexvols.setdefault(flexvol, []).append(
            "{}/{}".format(cfg.get("namespace") or "?",
                           cfg.get("name") or cfg.get("requestName") or "?"))
    else:
        unknown.append("{}/{}".format(cfg.get("namespace") or "?",
                                      cfg.get("name") or "?"))
for pool in sorted(pools):
    count, total = pools[pool]
    print("   {:24s} {} volume(s)   {:.1f} GiB provisioned".format(
        pool, count, total / float(1 << 30)))
shared = {k: v for k, v in flexvols.items() if len(v) > 1}
if shared:
    print()
    print("   FLEXVOLS WITH MORE THAN ONE TENANT — a SnapMirror break applies")
    print("   to the whole volume, so these stop together whether or not they")
    print("   were asked about:")
    for name in sorted(shared)[:12]:
        print("     {}  <- {}".format(name, ", ".join(sorted(shared[name])[:6])))
    if len(shared) > 12:
        print("     ... and {} more".format(len(shared) - 12))
if unknown:
    print()
    print("   {} claim(s) are a QTREE or a LUN inside a shared FlexVol, and".format(len(unknown)))
    print("   WHICH FlexVol is not recorded in Kubernetes at all — Trident")
    print("   stores the qtree name and nothing above it. Who they would stop")
    print("   together under SnapMirror can only be answered by the array.")
    for name in sorted(unknown)[:8]:
        print("     {}".format(name))
    if len(unknown) > 8:
        print("     ... and {} more".format(len(unknown) - 8))
' 2>/dev/null || echo "   unknown: python3 could not read the TridentVolume records."
fi
echo

ONTAP_BASE="${ONTAP_API_BASE:-}"
[ -z "$ONTAP_BASE" ] && [ -n "${ONTAP_MGMT_LIF:-}" ] && ONTAP_BASE="https://${ONTAP_MGMT_LIF}/api"

# The password never travels on the command line. With an address and a user
# but no ONTAP_PASS, ask for it on the terminal, without echo. A variable that
# is already set is used untouched, so automation keeps working.
if [ -n "$ONTAP_BASE" ] && [ -n "${ONTAP_USER:-}" ] && [ -z "${ONTAP_PASS:-}" ] && [ -t 0 ]; then
  read -rs -p "ONTAP password for ${ONTAP_USER}: " ONTAP_PASS; echo
fi

if [ -n "$ONTAP_BASE" ] && [ -n "${ONTAP_PASS:-}" ]; then
  AUTH="-u ${ONTAP_USER:-admin}:${ONTAP_PASS}"

  # Ask once, and REFUSE to print a section of empty headings if the array
  # cannot be reached. An unreachable filer printed as blank tables reads as
  # "nothing there" — and the commonest cause is mundane: the address is
  # reachable from the cluster but not from wherever this is being run.
  PROBE=$(curl -sk --max-time 20 -w '\n%{http_code}' $AUTH "$ONTAP_BASE/cluster?fields=name,version" 2>&1)
  CODE=${PROBE##*$'\n'}
  BODY=${PROBE%$'\n'*}
  if [ "$CODE" != "200" ]; then
    # THREE DIFFERENT ANSWERS, and this printed the same paragraph for all
    # of them. For example, a placeholder password
    # left in the command produced a clean HTTP 401 — the array answered
    # perfectly well and said "User is not authorized" — and this said
    # "THE ARRAY DID NOT ANSWER" and advised setting up a tunnel. Wrong
    # diagnosis, wrong remedy, and the person reading it went looking for
    # a network problem that did not exist.
    case "$CODE" in
      401|403)
        echo "   THE ARRAY REFUSED THE CREDENTIALS — this section was NOT collected."
        echo "     endpoint: $ONTAP_BASE"
        echo "     user:     ${ONTAP_USER:-admin}"
        echo "     status:   $CODE   $(echo "$BODY" | head -1 | tr -d '\n' | cut -c1-90)"
        echo
        echo "   The array is reachable and answered. What it rejected is the"
        echo "   user or the password: check ONTAP_USER / ONTAP_PASS, and that"
        echo "   the account has an http application login (ontapi/http) —"
        echo "   an ssh-only user gets exactly this."
        ;;
      000|"")
        echo "   THE ARRAY DID NOT ANSWER — this section was NOT collected."
        echo "     endpoint: $ONTAP_BASE"
        echo "     status:   no response"
        echo
        echo "   This is not a finding about the array. The usual cause is that"
        echo "   the management LIF is reachable from the cluster and not from"
        echo "   here — through a tunnel, set ONTAP_API_BASE to the local end:"
        echo "     ONTAP_API_BASE=https://127.0.0.1:9443/api bash tp-pre.sh"
        ;;
      *)
        echo "   THE ARRAY ANSWERED WITH AN ERROR — this section was NOT collected."
        echo "     endpoint: $ONTAP_BASE"
        echo "     status:   $CODE"
        echo "     said:     $(echo "$BODY" | head -2 | tr '\n' ' ' | cut -c1-160)"
        echo
        echo "   Reachable and authenticated, so this IS about the array or the"
        echo "   endpoint: a wrong path, an API version this build does not"
        echo "   have, or a proxy in the way. The status above is the clue."
        ;;
    esac
  else
  echo "-- Cluster --"
  printf '%s' "$BODY" | tp_only cluster
  echo "-- Aggregates and free space (the destination has to fit) --"
  curl -sk --max-time 20 $AUTH "$ONTAP_BASE/storage/aggregates?fields=name,space.block_storage.available,space.block_storage.size" 2>/dev/null \
    | tp_only aggregates 2>/dev/null
  # THE QUESTION. Section E counts what is provisioned; the lines above
  # count what the destination has. Printing both and comparing neither is
  # how an estate that does not fit gets proposed with a straight face.
  echo "-- DOES IT FIT --"
  if $HAVE_JQ && [ "${TP_BOUND_BYTES:-0}" -gt 0 ]; then
    AGG_FREE=$(curl -sk --max-time 20 $AUTH \
      "$ONTAP_BASE/storage/aggregates?fields=space.block_storage.available" 2>/dev/null \
      | jq -r '[.records[]?.space.block_storage.available // 0] | add // 0 | floor' 2>/dev/null)
    [ -n "$AGG_FREE" ] || AGG_FREE=0

    # Used, not provisioned. Thin provisioning is the norm and the two
    # differ by an order of magnitude; quoting provisioned as if it had to
    # be moved overstates every window it is used for.
    SRC_USED=$(curl -sk --max-time 40 $AUTH \
      "$ONTAP_BASE/storage/volumes?fields=name,space.used&max_records=8000" 2>/dev/null \
      | jq -r '[.records[]? | select((.name // "") | test("pvc[_-]"))
               | .space.used // 0] | add // 0 | floor' 2>/dev/null)
    [ -n "$SRC_USED" ] || SRC_USED=0

    printf '   provisioned in Kubernetes (bound)   %s GiB\n' \
      "$((TP_BOUND_BYTES / 1073741824))"
    printf '   free across every aggregate         %s GiB\n' \
      "$((AGG_FREE / 1073741824))"
    if [ "$SRC_USED" -gt 0 ]; then
      # A true number that reads as a failure is a bad number. 485 empty
      # FlexVols come to ~190 MB, and printed as "0 GiB" that looks like the
      # query broke rather than like an empty estate.
      if [ "$SRC_USED" -ge 1073741824 ]; then
        printf '   actually USED on this array today   %s GiB   (volumes named *pvc*)\n' \
          "$((SRC_USED / 1073741824))"
      else
        printf '   actually USED on this array today   %s MiB   (volumes named *pvc*)\n' \
          "$((SRC_USED / 1048576))"
      fi
      echo "     Provisioned is not used. With thin provisioning the two"
      echo "     differ by an order of magnitude, and only the used bytes"
      echo "     have to move."
      # An empty estate fits anywhere. Saying "it fits" without saying that
      # is how an empty estate gets quoted about a full one.
      if [ "$((SRC_USED * 100))" -lt "$TP_BOUND_BYTES" ]; then
        echo
        echo "   *** THE SOURCE IS ESSENTIALLY EMPTY ***"
        echo "     Under 1% of what is provisioned has been written. Any"
        echo "     answer below about whether it fits is true and proves"
        echo "     nothing: there is nothing to move yet. Expect this on a"
        echo "     new cluster. On one in use it means the claims were"
        echo "     provisioned and never used, which is its own finding."
      fi
    else
      echo "   actually used                       NOT VISIBLE from here"
      echo "     No volume on this array looks like a Trident volume, so the"
      echo "     source is somewhere else. Ask for its USED figure before"
      echo "     promising anything: provisioned is not what has to move."
    fi
    echo
    tp_fit_verdict "$TP_BOUND_BYTES" "$AGG_FREE"
    echo "   Snapshot reserve and SnapMirror overhead are ON TOP of this."
  else
    echo "   NOT COMPUTED — needs jq and a claim total from section E."
  fi

  echo "-- SVMs and the protocols they actually serve --"
  curl -sk --max-time 20 $AUTH "$ONTAP_BASE/svm/svms?fields=name,state,nfs.enabled,iscsi.enabled" 2>/dev/null \
    | tp_only svms 2>/dev/null
  echo "   nfs.enabled creates the protocol; it does NOT start the service."
  echo "-- Licences --"
  for L in snapmirror flexclone nfs iscsi; do
    printf '   %-11s ' "$L"
    curl -sk --max-time 15 $AUTH "$ONTAP_BASE/cluster/licensing/licenses?name=$L" 2>/dev/null \
      | tp_only license 2>/dev/null
    echo
  done
  echo "-- SVM peering (for SnapMirror) --"
  curl -sk --max-time 20 $AUTH "$ONTAP_BASE/svm/peers?fields=svm.name,peer.svm.name,state" 2>/dev/null \
    | tp_only peers 2>/dev/null
  echo "   'peered', not 'pending'. A pending peer looks exactly like one that"
  echo "   worked until the first relationship is created."
  fi
else
  echo "   The array itself was not asked — no ONTAP credentials in the"
  echo "   environment. Everything above in this section came from the"
  echo "   cluster, and it is most of what a design needs."
  echo
  echo "   FOUR THINGS ARE GENUINELY ONLY ON THE FILER, and no amount of"
  echo "   reading Kubernetes will produce them:"
  echo "     1. FREE space per aggregate. Trident records what it created,"
  echo "        never what is left — so the provisioned totals above say"
  echo "        what has to fit and not whether it does."
  echo "     2. Whether the destination SVM NFS SERVICE is started (not"
  echo "        just the protocol enabled) and whether its export policy has"
  echo "        RULES. The default policy exists with zero rules and denies"
  echo "        everyone — a backend built against it provisions and never"
  echo "        mounts."
  echo "     3. Licences: snapmirror, and flexclone for the wave shape."
  echo "     4. Whether the SVMs are peered, and in which direction."
  echo
  echo "   Ask whoever has the array for those four, or re-run with:"
  echo "     ONTAP_MGMT_LIF=<lif> ONTAP_USER=admin bash tp-pre.sh   (asks for the password)"
  echo "   (through a tunnel: ONTAP_API_BASE=https://127.0.0.1:9443/api)"
fi

# ── Which NFS server is behind each NFS volume, and which versions it answers ─
#
# Asked BEFORE anything is migrated because the answer decides the copy engine
# and with it how long the application is stopped. A server that answers
# NFSv3 lets XCP copy while the application runs. One that only answers
# NFSv4 lets XCP run only with the application stopped. Anything else, and
# anything not checked, gets the standard engine.
#
# Read-only, in two parts. The volumes come from PersistentVolumes, never from
# a pod. The versions are asked of the server itself, FROM THIS MACHINE, with
# the ONC RPC NULL procedure of the NFS program (100003), version 3 and then
# 4. NULL does nothing on the server and carries no data. Nothing is mounted
# and nothing is written, here or on the server. The order is rpcinfo, then
# python3 doing the same call by hand on TCP 2049, then "not checked". A
# machine that does not reach the server says so, and says what to run from a
# node that does. "Not checked" is never "no NFSv3".
#
# It proves the server ANSWERS a version. It does not prove an export may be
# mounted over it, because an export policy can refuse a client whatever the
# protocol says. Nothing is downloaded: a missing tool is named and skipped.
TP_NFS_PY='
import os, socket, struct, sys
PORT = int(os.environ.get("TP_NFS_PORT") or 2049)
WAIT = float(os.environ.get("TP_NFS_WAIT") or 5)
def _read(sock, n):
    data = b""
    while len(data) < n:
        got = sock.recv(n - len(data))
        if not got:
            raise OSError("the server closed the connection")
        data += got
    return data
def null_call(sock, vers):
    xid = 0x74700000 + vers
    body = struct.pack(">6I", xid, 0, 2, 100003, vers, 0)
    body += struct.pack(">4I", 0, 0, 0, 0)
    sock.sendall(struct.pack(">I", 0x80000000 | len(body)) + body)
    head = struct.unpack(">I", _read(sock, 4))[0]
    if not head & 0x80000000:
        return "unknown"
    data = _read(sock, head & 0x7FFFFFFF)
    if len(data) < 24:
        return "unknown"
    got_xid, mtype, rstat = struct.unpack(">3I", data[:12])
    if got_xid != xid or mtype != 1 or rstat != 0:
        return "unknown"
    vlen = struct.unpack(">I", data[16:20])[0]
    at = 20 + ((vlen + 3) // 4) * 4
    if len(data) < at + 4:
        return "unknown"
    accepted = struct.unpack(">I", data[at:at + 4])[0]
    if accepted == 0:
        return "yes"
    if accepted in (1, 2):
        return "no"
    return "unknown"
server = sys.argv[1]
try:
    sock = socket.create_connection((server, PORT), timeout=WAIT)
except Exception:
    print("v3=unknown v4=unknown")
    raise SystemExit(0)
seen = {}
for vers in (3, 4):
    try:
        sock.settimeout(WAIT)
        seen[vers] = null_call(sock, vers)
    except Exception:
        seen[vers] = "unknown"
        break
sock.close()
print("v3=%s v4=%s" % (seen.get(3, "unknown"), seen.get(4, "unknown")))
'

# tp_nfs_probe <server> — sets TP_NFS_V3 and TP_NFS_V4 to yes, no or unknown,
# and TP_NFS_HOW to the tool that answered (empty when none did).
tp_nfs_probe() {
  local srv="$1" v out
  TP_NFS_V3=unknown; TP_NFS_V4=unknown; TP_NFS_HOW=""
  local TO=""; command -v timeout >/dev/null 2>&1 && TO="timeout 10"
  if command -v rpcinfo >/dev/null 2>&1; then
    for v in 3 4; do
      out=$($TO rpcinfo -T tcp "$srv" 100003 "$v" 2>&1)
      case "$out" in
        *"ready and waiting"*) eval "TP_NFS_V$v=yes" ;;
        *"is not available"*|*"version mismatch"*) eval "TP_NFS_V$v=no" ;;
      esac
    done
    if [ "$TP_NFS_V3" != unknown ] || [ "$TP_NFS_V4" != unknown ]; then
      TP_NFS_HOW="rpcinfo"; return 0
    fi
    # rpcinfo asks the portmapper, which a server that only serves NFSv4 may
    # not run. The same question straight to port 2049 is still worth asking.
  fi
  if command -v python3 >/dev/null 2>&1; then
    out=$($TO python3 -I -c "$TP_NFS_PY" "$srv" 2>/dev/null)
    case "$out" in
      v3=*" v4="*)
        TP_NFS_V3=${out#v3=}; TP_NFS_V3=${TP_NFS_V3%% *}
        TP_NFS_V4=${out##*v4=}
        if [ "$TP_NFS_V3" != unknown ] || [ "$TP_NFS_V4" != unknown ]; then
          TP_NFS_HOW="python3"; return 0
        fi
        TP_NFS_V3=unknown; TP_NFS_V4=unknown ;;
    esac
  fi
  return 0
}

# The same words the product's assessment uses.
tp_nfs_engine() {   # <v3> <v4> <checked: 0|1>
  if [ "$3" != 1 ] || [ "$1" = unknown ]; then
    echo "standard engine (NFS versions not checked)"
  elif [ "$1" = yes ]; then echo "XCP live (NFSv3 reachable)"
  elif [ "$2" = yes ]; then echo "XCP only with the application stopped (NFSv4 only)"
  else echo "standard engine (neither NFSv3 nor NFSv4 answered)"
  fi
}

tp_nfs_versions() {  # <v3> <v4> <checked: 0|1>
  [ "$3" = 1 ] || { echo "not checked from this machine"; return; }
  local names="" unk=""
  [ "$1" = yes ] && names="NFSv3"
  [ "$2" = yes ] && names="${names:+$names and }NFSv4"
  [ "$1" = unknown ] && unk="NFSv3"
  [ "$2" = unknown ] && unk="${unk:+$unk and }NFSv4"
  [ -n "$names" ] || names="neither NFSv3 nor NFSv4"
  [ -n "$unk" ] && names="$names ($unk not checked)"
  echo "$names"
}

echo
echo "-- NFS servers behind the claims (read-only, asked from this machine) --"
if ! $HAVE_JQ; then
  echo "   skipped: jq is missing here, and the volumes cannot be read without it."
else
  TP_NFS_DIR=$(mktemp -d 2>/dev/null || echo "")
  TP_NFS_ROWS=""
  TP_NFS_OK=0
  TP_NFS_WHY=""
  if [ -n "$TP_NFS_DIR" ] \
     && { TP_RD_QUIET=1 tp_read "the PersistentVolume list (NFS servers)" "$TP_NFS_DIR/pv" $K get pv -o json \
          || { TP_NFS_WHY=$TP_WHY; false; }; } \
     && { TP_RD_QUIET=1 tp_read "the StorageClass list (NFS servers)" "$TP_NFS_DIR/sc" $K get sc -o json \
          || { TP_NFS_WHY=$TP_WHY; false; }; }; then
    TP_NFS_OK=1
    TP_NFS_ROWS=$(jq -r --slurpfile sc "$TP_NFS_DIR/sc" '
      ($sc[0].items // []) as $scs
      | def nfsinfo:
          if .spec.nfs then {server: .spec.nfs.server, path: (.spec.nfs.path // "-")}
          elif ((.spec.csi.driver // "") | test("nfs"))
               and ((.spec.csi.volumeAttributes.server // "") != "")
            then {server: .spec.csi.volumeAttributes.server,
                  path: (.spec.csi.volumeAttributes.share // "-")}
          else empty end;
        def pin: [ .[]? | split(",")[] | gsub("^ +| +$"; "") | select(test("^(nfs)?vers=[0-9.]+$")) ];
        [ .items[]? | select(.status.phase == "Bound") | . as $pv | nfsinfo as $n
          | {server: $n.server, path: $n.path,
             ns: ($pv.spec.claimRef.namespace // "-"),
             claim: (($pv.spec.claimRef.namespace // "-") + "/" + ($pv.spec.claimRef.name // "-")),
             pins: (((($pv.spec.mountOptions // []) | pin)
                     + ([ $scs[]? | select(.metadata.name == ($pv.spec.storageClassName // ""))
                          | (.mountOptions // []) | pin ] | add // [])) | unique)} ]
        | group_by(.server)[]
        | [ .[0].server,
            (map(.claim) | unique | length),
            (map(.ns) | unique | length),
            (map(.path) | unique | .[0:4] | join(",")),
            ((map(.pins[]) | unique | join(",")) | if . == "" then "-" else . end) ]
        | @tsv' "$TP_NFS_DIR/pv" 2>/dev/null) || {
      TP_NFS_OK=0; TP_NFS_WHY="jq could not parse the PersistentVolume list"
      tp_note_unread "the PersistentVolume list (NFS servers)" "$TP_NFS_WHY"; }
  fi
  if [ "$TP_NFS_OK" != 1 ]; then
    echo "   unknown: the PersistentVolumes or the StorageClasses could not be read${TP_NFS_WHY:+ ($TP_NFS_WHY)}."
  elif [ -z "$TP_NFS_ROWS" ]; then
    echo "   none: no bound PersistentVolume points at an NFS server."
  else
    # Which servers are an ONTAP the script already knows about. First the
    # data LIFs of Trident backends already in the cluster, then, when the
    # array credentials are set, the array itself.
    TP_NFS_LIFS=""
    if tp_read "the TridentBackendConfig list (data LIFs)" "$TP_RD/tp-lifs.$TP_RUN" $K get tbc -A -o json; then
      TP_NFS_LIFS=$(jq -r '.items[]? |
      "\(.spec.dataLIF // "") \(.metadata.name) \(.spec.svm // "-")"' < "$TP_RD/tp-lifs.$TP_RUN" 2>/dev/null)
    else
      echo "   Servers below are not matched to a Trident data LIF, because that list could not be read."
    fi
    rm -f "$TP_RD/tp-lifs.$TP_RUN"
    TP_NFS_TABLE=""
    TP_NFS_N=0
    while IFS=$'\t' read -r SRV NCLAIM NNS EXPORTS PINS; do
      [ -n "$SRV" ] || continue
      TP_NFS_N=$((TP_NFS_N + 1))
      [ "$TP_NFS_N" -gt 30 ] && continue
      tp_nfs_probe "$SRV"
      CHK=0; [ -n "$TP_NFS_HOW" ] && CHK=1
      VER=$(tp_nfs_versions "$TP_NFS_V3" "$TP_NFS_V4" "$CHK")
      ENG=$(tp_nfs_engine "$TP_NFS_V3" "$TP_NFS_V4" "$CHK")
      VENDOR="vendor not known"
      LIF=$(printf '%s\n' "$TP_NFS_LIFS" | awk -v s="$SRV" '$1 == s {print $2 " SVM " $3; exit}')
      if [ -n "$LIF" ]; then
        VENDOR="ONTAP (data LIF of Trident backend ${LIF})"
      elif [ -n "${ONTAP_BASE:-}" ] && [ -n "${ONTAP_PASS:-}" ]; then
        RESP=$(curl -sk --max-time 15 -u "${ONTAP_USER:-admin}:${ONTAP_PASS}" \
          "$ONTAP_BASE/network/ip/interfaces?ip.address=${SRV}&fields=svm.name" 2>/dev/null)
        NREC=$(printf '%s' "$RESP" | jq -r '.num_records // "x"' 2>/dev/null)
        if [ -z "$NREC" ] || [ "$NREC" = "x" ]; then
          VENDOR="vendor not known (the array did not answer)"
        elif [ "$NREC" != "0" ]; then
          VENDOR="ONTAP (SVM $(printf '%s' "$RESP" | jq -r '.records[0].svm.name // "-"'))"
        else
          VENDOR="not a data LIF of the ONTAP asked"
        fi
      fi
      TP_NFS_TABLE="${TP_NFS_TABLE}${SRV}"$'\t'"${VER}"$'\t'"${NCLAIM}"$'\t'"${NNS}"$'\t'"${VENDOR}"$'\t'"${ENG}"$'\t'"${EXPORTS}"$'\t'"${PINS}"$'\t'"${TP_NFS_HOW:--}"$'\n'
    done <<<"$TP_NFS_ROWS"
    printf '%s' "$TP_NFS_TABLE" | awk -F'\t' '
      BEGIN { printf "   %-22s %-34s %6s %4s  %s\n", "SERVER", "VERSIONS ANSWERED", "CLAIMS", "NS", "COPY ENGINE" }
      { printf "   %-22s %-34s %6s %4s  %s\n", $1, $2, $3, $4, $6 }'
    echo
    printf '%s' "$TP_NFS_TABLE" | while IFS=$'\t' read -r SRV VER NCLAIM NNS VENDOR ENG EXPORTS PINS HOW; do
      echo "   $SRV   $VENDOR"
      echo "     exports:  $EXPORTS"
      echo "     mount options naming a version (PV or class):  $PINS"
      if [ "$HOW" = "-" ]; then
        echo "     not checked from this machine. From a node that reaches the server, run:"
        echo "       rpcinfo -T tcp $SRV 100003 3"
        echo "       rpcinfo -T tcp $SRV 100003 4"
        echo "     'ready and waiting' means the server answers that version."
      else
        echo "     versions asked with: $HOW"
      fi
    done
    [ "$TP_NFS_N" -gt 30 ] && echo "   ... and $((TP_NFS_N - 30)) more servers, not asked (30 at most)."
    if ! command -v rpcinfo >/dev/null 2>&1 && ! command -v python3 >/dev/null 2>&1; then
      echo "   Neither rpcinfo nor python3 is installed here, so no server was asked."
    fi
    echo
    echo "   Why it matters for the copy time: a server that answers NFSv3 lets the"
    echo "   copy run while the application keeps running, and only a short stop is"
    echo "   left for the cutover. A server that answers only NFSv4 can be copied"
    echo "   fast only with the application stopped for the whole copy, so the"
    echo "   window is as long as the copy. Not checked means the standard engine"
    echo "   is assumed, and the copy pods find out the rest before anything stops."
  fi

  # WHAT A COPY TO ANOTHER PROTOCOL WOULD LOSE, PER PVC, FROM WHAT CAN BE READ.
  #
  # The migration refuses, before it stops anything, a loss nobody accepted by
  # name (`--accept-loss <pvc>=<kind>`). The refusal is cheaper to meet here,
  # in the assessment, than at the start of the window. This reads the PV list
  # and the StorageClass list already read above and mounts nothing: it knows
  # the NFS version the mount asks for (mountOptions of the PV, else of its
  # class) and whether the PVC is a block device. It does NOT know the
  # destination, so it says what is at risk and under which destination; what a
  # destination class really keeps is measured by the pre-flight, which names
  # the exact tokens per PVC.
  echo
  echo "-- PVC losses a copy can cause (read from the PVs, nothing mounted) --"
  if [ "$TP_NFS_OK" != 1 ]; then
    echo "   not checked: the PersistentVolumes or the StorageClasses could not be read."
  else
    TP_LOSS_ROWS=$(jq -r --arg nsf "${NS_FILTER:-}" --slurpfile sc "$TP_NFS_DIR/sc" '
      ($sc[0].items // []) as $scs
      | ([ $nsf | splits("[, ]+") | select(. != "") ]) as $only
      | def flat: [ .[]? | split(",")[] | gsub("^ +| +$"; "") | select(. != "") ];
      def version($o):
          ( [ $o[] | select(test("^(nfs)?vers=")) | sub("^(nfs)?vers="; "") ] | first )
          // ( [ $o[] | select(test("^minorversion=")) | "4." + sub("^minorversion="; "") ] | first )
          // "";
      # The same rule the migration plan uses to tell an NFS PV: "nfs",
      # "notnfs" or "unknown". A test runs both over the same PVs.
      def nfskind($sc):
          (.spec.csi.driver // "" | ascii_downcase) as $d
          | (.spec.csi.volumeAttributes // {}) as $a
          | ($a.protocol // "" | ascii_downcase) as $proto
          | ($a.backendType // "") as $bt
          | if .spec.nfs != null then "nfs"
            elif ($d | IN("smb.csi.k8s.io", "cephfs.csi.ceph.com", "file.csi.azure.com")) then
              (if $proto == "nfs" then "nfs" else "notnfs" end)
            elif ($d | test("nfs")) then "nfs"
            elif $d == "csi.trident.netapp.io" then
              if $proto == "block" then "notnfs"
              elif ($proto != "file" and ($bt | startswith("ontap-nas") | not)) then "unknown"
              elif $sc == null then (if ($bt | startswith("ontap-nas")) then "nfs" else "unknown" end)
              elif ($sc.parameters != null and ($sc.parameters | type) != "object") then "unknown"
              else
                ($sc.parameters["trident.netapp.io/nasType"]) as $t
                | if $t == null then "nfs"
                  elif ($t | type) != "string" then "unknown"
                  elif $t == "smb" then "notnfs"
                  elif (($t | ascii_downcase | gsub("^ +| +$"; "")) | IN("smb", "")) then "unknown"
                  else "nfs" end
              end
            elif ($bt | startswith("ontap-nas")) then "nfs"
            else "notnfs" end;
      [ .items[]? | select(.status.phase == "Bound") | . as $pv
        | ($pv.spec.claimRef // {}) as $ref
        | (($pv.spec.mountOptions // []) | flat) as $pvo
        | ([ $scs[]? | select(.metadata.name == ($pv.spec.storageClassName // ""))
             | (.mountOptions // []) | flat ] | add // []) as $sco
        | (version($pvo) as $a | if $a != "" then $a else version($sco) end) as $v
        | ($ref.name // "-") as $c
        | ($ref.namespace // "-") as $n
        | ([ $scs[]? | select(.metadata.name == ($pv.spec.storageClassName // "")) ] | first) as $scobj
        | ($pv | nfskind($scobj)) as $kind
        | select(($only | length) == 0 or ($only | index($n)))
        | if ($pv.spec.volumeMode // "Filesystem") == "Block" then
            [$n, $c, "Block PVC: copied byte for byte, no file attribute is lost"]
          elif $kind == "unknown" then
            [$n, $c, "not checked here: whether this PVC is NFS or SMB could not be established (Trident NAS type of its class not readable), so it is not assumed free of losses"]
          elif $kind == "nfs" then
            if $v == "" then
              [$n, $c, "NFS version not stated in mountOptions: not checked here, this assessment mounts nothing, the pre-flight measures the version with a read-only pod and names the loss for this PVC"]
            elif ($v | startswith("4")) then
              [$n, $c, "source NFSv\($v): NFSv4 ACLs are lost on an NFSv3 destination, accept with --accept-loss \($c)=nfsv4-acl. On a block destination they never travel and that is only a note, nothing to accept"],
              (if $v == "4.2" then
                 [$n, $c, "source NFSv4.2: user xattrs are lost on a destination that does not mount NFSv4.2, accept with --accept-loss \($c)=xattr"]
               else empty end)
            else
              [$n, $c, "source NFSv\($v): NFSv4 ACLs are not exposed to the copy; POSIX ACLs, xattrs and sub-second times depend on the destination class, the pre-flight measures them"]
            end
          else
            [$n, $c, "not checked here: what a destination keeps of POSIX ACLs, xattrs and sub-second times is measured by the pre-flight"]
          end
      ] | sort_by(.[0], .[1])[] | @tsv' "$TP_NFS_DIR/pv" 2>/dev/null) || {
      TP_LOSS_ROWS=""; echo "   not checked: jq could not parse the PersistentVolume list."; }
    if [ -z "$TP_LOSS_ROWS" ]; then
      echo "   none: no bound PersistentVolume to read${NS_FILTER:+ in the namespaces asked ($NS_FILTER)}."
    else
      printf '%s\n' "$TP_LOSS_ROWS" | awk -F'\t' '
        $1 != ns { ns = $1; printf "   namespace %s\n", ns }
        { printf "     PVC %s/%s: %s\n", $1, $2, $3 }'
      echo "   The destination decides which of these happen. Run the pre-flight with the"
      echo "   destination class: it lists, per PVC and namespace, what is lost and the"
      echo "   one --accept-loss line to paste."
    fi
  fi
  [ -n "$TP_NFS_DIR" ] && rm -rf "$TP_NFS_DIR"
fi

# ============================================================================
sec "G. THE APPLICATIONS, AND WHETHER THE VOLUME HOLDS THEIR DATA"

# WHY THIS SECTION EXISTS, AND WHY IT IS IN THE PRE-ASSESSMENT AND NOT IN THE
# MIGRATION.
#
# A Redis configured with
# `--save "" --appendonly no` held 5000 keys and its volume held no files at
# all. `tp auto` copied it, validated it, cut it over, called the two trees
# `identical` and exited 0: `copied 1 · validated 1 · cut over 1`. Afterwards
# `DBSIZE` was 0.
#
# Nothing in the product could have caught that. Every check compares
# the source with the destination, and an empty source matches an empty
# destination perfectly. The only place the question can be asked is BEFORE
# anything is planned, from outside the container, which is here.
#
# THE RULE THIS SECTION IS WRITTEN UNDER: nothing runs inside the customer's
# containers. No `exec`, no `cp`, no port-forward, no shell. So the used size
# of a volume cannot be read the way a person would read it — with `du` — and
# everything below is an attempt to answer the same question from outside:
#
#   the kubelet publishes per-claim usedBytes and inodesUsed  (a GET, but it
#     needs `get nodes/proxy`, which is an administrator's read and some
#     customers will refuse it — asked for below so the answer is on record)
#   the ARRAY knows the used size of the FlexVol behind each claim, and
#     section F already talks to it
#   and where neither is available this says CANNOT SAY, because a volume
#     nobody could measure must not be reported as a full one.
TP_BLOB_MARK="@@TP-PRE-BLOB@@"
TP_UNREAD_MARK="@@TP-PRE-UNREAD@@"

# tp_blob <label> <command...> — run a read, wrapped in a marker line so one
# python program can be handed a dozen different documents on one stdin
# without a single temporary file on their disk. The marker starts a line of
# its own; kubectl's JSON is indented, so no value inside a document can ever
# be mistaken for one.
tp_blob() {
  _bl=$1; shift
  printf '\n%s %s\n' "$TP_BLOB_MARK" "$_bl"
  TP_RD_QUIET=1 tp_read "the $_bl document (section G)" "$TP_RD/tp-blob.$TP_RUN" "$@"; _brc=$?
  if [ "$_brc" -eq 1 ]; then
    printf '%s %s\n' "$TP_UNREAD_MARK" "$(tail -n 1 "$TP_UNREAD_LOG" | cut -f2)"
  elif [ "$_brc" -eq 0 ]; then
    cat "$TP_RD/tp-blob.$TP_RUN"
  fi
  rm -f "$TP_RD/tp-blob.$TP_RUN"
}

# Trident Protect spells it `exechooks`, Astra Control spelled it
# `executionhooks`, and asking for a resource the cluster does not have is an
# error rather than an empty list. So the CRDs are discovered first and only
# what exists is read. `exechooksruns` — the RESULTS of past hook runs — is
# deliberately not matched: it is history, and this is about what is defined.
TP_HOOK_RESOURCES=""
if tp_read "the list of resource types (hooks)" "$TP_RD/tp-hookres.$TP_RUN" $K api-resources --namespaced=true --verbs=list -o name; then
  TP_HOOK_RESOURCES=$(grep -E '^(exechooks|executionhooks)\.' "$TP_RD/tp-hookres.$TP_RUN" | sort -u)
fi
rm -f "$TP_RD/tp-hookres.$TP_RUN"

# The nodes worth asking the kubelet about: the ones running a pod that holds
# a claim. Asking every node in a large estate is a lot of calls for nothing.
#
# Fetched ONCE and kept, because the same document is the input to the section
# itself. Two `get pods -A` on a large estate is two large documents over the
# wire to answer one question.
TP_PODS_JSON=""; TP_PODS_JSON_OK=true
if TP_RD_QUIET=1 tp_read "the pod list (cluster-wide, for the nodes worth asking the kubelet about)" "$TP_RD/tp-podsall.$TP_RUN" $K get pods -A -o json; then
  TP_PODS_JSON=$(cat "$TP_RD/tp-podsall.$TP_RUN")
else
  TP_PODS_JSON_OK=false
  echo "   unknown: the pod list could not be read ($TP_WHY), so no node was chosen for the kubelet statistics."
fi
rm -f "$TP_RD/tp-podsall.$TP_RUN"
TP_STAT_NODES=""
TP_STAT_NODES_ALL=0
TP_STAT_PICKED=false
if [ -n "${TP_NS_FILE:-}" ] && [ -n "$TP_PODS_JSON" ]; then
  # The nodes with most mounted claims first, up to the cap of the run, read a
  # pod at a time: jq over every pod of a large cluster took 430 MiB.
  _cap=100; ${TP_ALL_NODES:-false} && _cap=0
  printf '%s\n' "$TP_PODS_JSON" > "$TP_RD/tp-statpods.$TP_RUN"
  if TP_STAT_PICK=$(python3 -I "${TP_NS_FILE:-}" stats-nodes "$TP_RD/tp-statpods.$TP_RUN" "$_cap"); then
    TP_STAT_NODES_ALL=$(printf '%s\n' "$TP_STAT_PICK" | head -1 | cut -d' ' -f2)
    TP_STAT_NODES=$(printf '%s\n' "$TP_STAT_PICK" | tail -n +2)
    TP_STAT_PICKED=true
  fi
  rm -f "$TP_RD/tp-statpods.$TP_RUN"
fi
if ! $TP_STAT_PICKED && $HAVE_JQ; then
  TP_STAT_NODES_ALL=$(printf '%s' "$TP_PODS_JSON" | jq -r '
    .items[]?
    | select([(.spec.volumes // [])[] | select(.persistentVolumeClaim)] | length > 0)
    | .spec.nodeName // empty' 2>/dev/null | sort -u | grep -c . || true)
  TP_STAT_NODES=$(printf '%s' "$TP_PODS_JSON" | jq -r '
    .items[]?
    | select([(.spec.volumes // [])[] | select(.persistentVolumeClaim)] | length > 0)
    | .spec.nodeName // empty' 2>/dev/null | sort -u | head -100)
fi

TP_ONTAP_AUTH=""
if [ -n "${ONTAP_BASE:-}" ] && [ -n "${ONTAP_PASS:-}" ]; then
  TP_ONTAP_AUTH="-u ${ONTAP_USER:-admin}:${ONTAP_PASS}"
fi
tp_ontap_volumes() {
  [ -n "$TP_ONTAP_AUTH" ] || return 0
  curl -sk --max-time 40 $TP_ONTAP_AUTH \
    "$ONTAP_BASE/storage/volumes?fields=name,space.used,space.size&max_records=8000"
}

# `2>/dev/null`, and NOT `2>&1 | head -1` the way the volumesnapshot line
# above can afford to. nodes/proxy is cluster-scoped, so kubectl prints
# "Warning: resource 'nodes' is not namespace scoped" to stderr FIRST — and
# with stderr folded in, `head -1` reports the warning as the answer. The
# report then read
#   may read the kubelet's own volume statistics: Warning: resource ...
# which is neither yes nor no.
echo -n "   may read the kubelet's own volume statistics: "
tp_can_i "the permission to read nodes/proxy" get nodes --subresource=proxy
echo "   That read is what gives a used size per claim without entering any"
echo "   container. If it says no, the used sizes below come from the array or"
echo "   not at all — and 'not at all' is printed as CANNOT SAY, never as 0."
if [ "${TP_STAT_NODES_ALL:-0}" -gt 100 ] 2>/dev/null && ! ${TP_ALL_NODES:-false}; then
  echo "   NOTE: $TP_STAT_NODES_ALL nodes mount a claim and only 100 were asked, those"
  echo "   with most claims. Claims on the rest are unmeasured and appear below as such."
  echo "   --all-nodes asks every one."
fi
if [ -n "$TP_HOOK_RESOURCES" ]; then
  echo "   execution hook resources on this cluster: $(echo "$TP_HOOK_RESOURCES" | tr '\n' ' ')"
else
  echo "   no ExecutionHook/ExecHook resource type exists here (no Trident"
  echo "   Protect, no Astra Control), so there are none to read."
fi
echo

# The whole section is one program, handed every document it needs on stdin.
# In a shell variable rather than inline so it can contain both kinds of
# quote, and so `python3 -c` gets it whole.
TP_SECTION_G=$(cat <<'TP_PY'
import calendar
import json
import re
import sys
import time

MARK = "@@TP-PRE-BLOB@@"
UNREAD_MARK = "@@TP-PRE-UNREAD@@"
UNREAD = {}
MIB = 1024.0 * 1024.0
GIB = MIB * 1024.0

# An application that has been serving for a day has had time to write
# something. Under that, an empty volume is a deployment that only just
# started and says nothing at all.
MIN_AGE_HOURS = 24.0
# "Nearly nothing", as an absolute floor. A freshly made filesystem is not
# empty — a 1 GiB ext4 carries tens of megabytes of its own metadata before
# anybody writes a byte — so "used == 0" alone would miss every formatted
# volume that was never written to.
NEARLY_EMPTY_BYTES = 64 * 1024 * 1024


def fail(message):
    print("   THIS SECTION COULD NOT BE COMPLETED: %s" % message)
    print("   Read it as 'not checked'. Nothing above this section depends")
    print("   on it, and nothing below it should be quoted.")


def blobs():
    """label -> [text], in the order they were produced."""
    out, label, buf = {}, None, []
    for line in sys.stdin.read().splitlines():
        if line.startswith(MARK):
            if label is not None:
                out.setdefault(label, []).append("\n".join(buf))
            label, buf = line[len(MARK):].strip(), []
        elif line.startswith(UNREAD_MARK):
            UNREAD[label] = line[len(UNREAD_MARK):].strip()
        elif label is not None:
            buf.append(line)
    if label is not None:
        out.setdefault(label, []).append("\n".join(buf))
    return out


RAW = blobs()
# The pod list was refused: nothing below may conclude anything from no pod.
PODS_UNREAD = "pods-unread" in RAW


def texts(label):
    return RAW.get(label) or []


def one(label):
    got = texts(label)
    return got[0] if got else ""


def as_json(text):
    try:
        return json.loads(text) or {}
    except Exception:
        return {}


def items(label, index=0):
    got = texts(label)
    if index >= len(got):
        return []
    got = as_json(got[index]).get("items")
    return got if isinstance(got, list) else []


def hours_since(stamp):
    """Hours since an RFC 3339 UTC timestamp, or -1 when it cannot be read.

    Through calendar.timegm and never through the local clock. Kubernetes
    always writes UTC with a Z, and the same function read through a local
    timezone is what made the estate-is-moving check an hour wrong on every
    jumphost west or east of UTC.
    """
    try:
        return (time.time()
                - calendar.timegm(time.strptime(stamp, "%Y-%m-%dT%H:%M:%SZ"))) / 3600.0
    except Exception:
        return -1.0


def human_age(hours):
    if hours < 0:
        return "age unknown"
    if hours < 48:
        return "up %dh" % int(hours)
    return "up %dd" % int(hours / 24)


def quantity_bytes(text):
    """A Kubernetes quantity — 200Mi, 1Gi, 500M — in bytes, or None.

    Needed to answer a question the kubelet's own numbers raise: is the
    figure it just gave even ABOUT this claim?
    """
    match = re.match(r"^\s*([0-9.]+)\s*([A-Za-z]*)\s*$", text or "")
    if not match:
        return None
    scale = {"": 1.0, "k": 1e3, "K": 1e3, "M": 1e6, "G": 1e9, "T": 1e12,
             "P": 1e15, "Ki": 1024.0, "Mi": 1024.0 ** 2, "Gi": 1024.0 ** 3,
             "Ti": 1024.0 ** 4, "Pi": 1024.0 ** 5}
    if match.group(2) not in scale:
        return None
    return float(match.group(1)) * scale[match.group(2)]


def human_bytes(value):
    if value is None:
        return "?"
    if value >= GIB:
        return "%.1f GiB" % (value / GIB)
    if value >= MIB:
        return "%.0f MiB" % (value / MIB)
    return "%d B" % int(value)


# ── the embedded tables, read back from the shell ───────────────────────────
ENGINES = []
for row in one("engines").splitlines():
    row = row.strip()
    if not row or row.startswith("#"):
        continue
    parts = row.split(";")
    if len(parts) < 5:
        continue
    try:
        pattern = re.compile(parts[1].strip(), re.I)
    except re.error:
        continue
    ENGINES.append({
        "name": parts[0].strip(),
        "match": pattern,
        "kinds": [k.strip() for k in parts[2].split(",") if k.strip()],
        "memory_first": parts[3].strip() == "memory-first",
        "hook": ";".join(parts[4:]).strip(),
    })

try:
    NOT_THE_ENGINE = re.compile(one("engine-not").strip() or "(?!)", re.I)
except re.error:
    NOT_THE_ENGINE = re.compile("(?!)")

ENGINE_BY_KIND = {}
for engine in ENGINES:
    for kind in engine["kinds"]:
        ENGINE_BY_KIND[kind] = engine


def engine_for_image(image):
    """Which engine this image is, or None. The exclusions are the whole
    difficulty: `postgres` is in `postgres-operator` and in
    `postgres-exporter`, and neither of them holds a byte of the database."""
    low = (image or "").lower()
    if not low or NOT_THE_ENGINE.search(low):
        return None
    for engine in ENGINES:
        if engine["match"].search(low):
            return engine
    return None


def persistence_switched_off(container):
    """(rdb_off, aof_off, said_anything) from a container's own arguments.

    ONLY the command and the arguments. Environment variable VALUES are not
    read here, and written nowhere — one of them is a password often enough
    that the rule is worth more than the extra coverage — and the
    configuration file inside the image cannot be read without entering the
    container, which is the line this whole section is written not to cross.

    So this answers conclusively when the arguments say so, and stays quiet
    otherwise. It never reports the arguments themselves: a command line
    carries credentials as often as an environment variable does.
    """
    argv = list(container.get("command") or []) + list(container.get("args") or [])
    tokens = []
    for arg in argv:
        arg = "%s" % arg
        if " " in arg or "\t" in arg:
            # A shell-wrapped command: `sh -c "redis-server --save ''"`.
            tokens.extend(arg.split())
        else:
            # Appended whole, empty string included: `["--save", ""]` is the
            # exact shape of the configuration that emptied the volume, and
            # splitting it would make the empty argument disappear.
            tokens.append(arg)

    def value_after(index):
        return tokens[index + 1] if index + 1 < len(tokens) else ""

    def clean(text):
        return ("%s" % text).strip().strip('"').strip("'")

    saves, aof = [], None
    for index, token in enumerate(tokens):
        bare = clean(token)
        if bare in ("--save", "save"):
            saves.append(clean(value_after(index)))
        elif bare.startswith("--save="):
            saves.append(clean(bare.split("=", 1)[1]))
        elif bare in ("--appendonly", "appendonly"):
            aof = clean(value_after(index)).lower()
        elif bare.startswith("--appendonly="):
            aof = clean(bare.split("=", 1)[1]).lower()
    rdb_off = bool(saves) and all(value == "" for value in saves)
    return rdb_off, aof == "no", bool(saves) or aof is not None

# ── the report itself, in one function ──────────────────────────────────────
#
# One function, so that a defect in it prints a sentence rather than a
# traceback into the middle of a customer's report, and so that a reader can
# always tell "this did not run" from "there was nothing to say".
def report():

    for _label in sorted(UNREAD):
        print("   unknown: the %s read could not be made (%s), so everything in this section"
              % (_label, UNREAD[_label] or "no reason given"))
        print("   that depends on it was worked out from an empty answer and is not a finding.")

    # ── what the cluster said ───────────────────────────────────────────────────
    PODS = []
    for pod in items("pods"):
        meta = pod.get("metadata") or {}
        spec = pod.get("spec") or {}
        status = pod.get("status") or {}
        claims = []
        for volume in (spec.get("volumes") or []):
            claim = (volume.get("persistentVolumeClaim") or {}).get("claimName")
            if claim:
                claims.append(claim)
        PODS.append({
            "ns": meta.get("namespace") or "",
            "name": meta.get("name") or "",
            "node": spec.get("nodeName") or "",
            "phase": status.get("phase") or "",
            "hours": hours_since(status.get("startTime")
                                 or meta.get("creationTimestamp") or ""),
            "claims": claims,
            "containers": list(spec.get("containers") or []),
            "fsgroup": (spec.get("securityContext") or {}).get("fsGroup"),
        })

    CLAIMS = {}
    for pvc in items("pvcs"):
        meta = pvc.get("metadata") or {}
        spec = pvc.get("spec") or {}
        status = pvc.get("status") or {}
        key = (meta.get("namespace") or "", meta.get("name") or "")
        CLAIMS[key] = {
            "sc": spec.get("storageClassName") or "-",
            "mode": spec.get("volumeMode") or "Filesystem",
            "phase": status.get("phase") or "",
            "pv": spec.get("volumeName") or "",
            "bytes": quantity_bytes(
                (status.get("capacity") or {}).get("storage")
                or (((spec.get("resources") or {}).get("requests") or {})
                    .get("storage"))),
        }

    OPERATORS = []
    for line in one("operators").splitlines():
        parts = line.split("\t")
        if len(parts) >= 6 and parts[1]:
            OPERATORS.append({"ns": parts[0], "kind": parts[1], "name": parts[2],
                              "how": parts[3], "strategy": parts[4],
                              "others": parts[5]})

    # ── 1. which engines are here ───────────────────────────────────────────────
    print("-- Data engines, and what a copy of their volume does not contain --")

    engines_by_ns = {}
    for operator in OPERATORS:
        engine = ENGINE_BY_KIND.get(operator["kind"])
        if engine:
            engines_by_ns.setdefault((operator["ns"], engine["name"]), []).append(
                "%s/%s" % (operator["kind"], operator["name"]))

    rows, found_engines, memory_first_here = [], {}, []
    engine_pods_without_a_claim = []
    for pod in PODS:
        matched = None
        for container in pod["containers"]:
            matched = engine_for_image(container.get("image"))
            if matched:
                break
        if not matched:
            continue
        found_engines[matched["name"]] = matched
        crs = engines_by_ns.get((pod["ns"], matched["name"])) or []
        evidence = ("its operator: " + ", ".join(sorted(set(crs)))) if crs \
            else "the container image"
        if not pod["claims"]:
            engine_pods_without_a_claim.append(
                (pod["ns"], pod["name"], matched["name"], pod["phase"]))
        for claim in sorted(set(pod["claims"])):
            rows.append((pod["ns"], pod["name"], matched["name"], claim, evidence,
                         pod["hours"], matched))
        if matched["memory_first"] and pod["claims"]:
            # Only where it holds a claim. ArgoCD's own Redis runs with
            # `--save "" --appendonly no` on nearly every cluster and holds
            # no volume at all — a true statement about a cache, and noise in
            # a report about which volumes to move.
            memory_first_here.append((pod, matched))

    # An operator whose kind names an engine, in a namespace where no image
    # matched. It is still that engine: the custom resource is the operator
    # saying so, and an image can be renamed, mirrored or built in-house.
    for (namespace, name), crs in sorted(engines_by_ns.items()):
        if not any(row[0] == namespace and row[2] == name for row in rows):
            engine = [e for e in ENGINES if e["name"] == name][0]
            found_engines[name] = engine
            rows.append((namespace, "-", name, "-",
                         "its operator: " + ", ".join(sorted(set(crs))), -1.0,
                         engine))

    if not rows and (engine_pods_without_a_claim or engines_by_ns):
        print("   an engine runs here and NONE of them holds a claim. Every one")
        print("   of them is listed below, and storage migration moves nothing")
        print("   of theirs.")
    elif not rows and PODS_UNREAD:
        print("   unknown: the pods could not be read, so no engine was looked for in them.")
    elif not rows:
        print("   none recognised. That is a real answer only if the engines here")
        print("   are ones it knows: this matches on the container image and on the")
        print("   custom resource, so an in-house image serving an in-house")
        print("   database is invisible to it. Ask what each namespace runs.")
    else:
        half_ = " (unknown: pods or owners not read)" if one("pods-unread") or one("owners-unread") else ""
        for namespace, pod, name, claim, evidence, hours, _engine in sorted(rows):
            print("   %-38s %-13s %-24s %s%s"
                  % (namespace + "/" + pod, name, claim, evidence, half_))
        print()
        print("   What NetApp's own published execution hook does to each of these")
        print("   BEFORE a snapshot is taken (github.com/NetApp/Verda) — which is")
        print("   the shortest statement there is of what each engine holds")
        print("   somewhere other than its volume:")
        for name in sorted(found_engines):
            print("     %s" % name)
            print("       %s" % found_engines[name]["hook"])
        print()
        print("   THE COPY RUNS NO HOOKS. Where the application is STOPPED first")
        print("   this mostly does not matter: every engine above flushes on a")
        print("   clean shutdown. Where it cannot be stopped — see the operators")
        print("   that refuse zero, at the end of this section — the copy is taken")
        print("   from a live engine, and each line above is what would be missing")
        print("   from it.")

    if PODS_UNREAD:
        print("   unknown: the pods could not be read, so engines with no claim and engines")
        print("   that keep their data in memory were not looked for.")

    if engine_pods_without_a_claim:
        print()
        print("   *** A DATA ENGINE THAT HOLDS NO CLAIM AT ALL ***")
        for namespace, pod, name, phase in sorted(engine_pods_without_a_claim):
            print("     %s/%s   %s   (%s)" % (namespace, pod, name, phase))
        print("     Its data is on an emptyDir, a hostPath, or somewhere off this")
        print("     cluster entirely. Migrating storage moves NOTHING of it, and")
        print("     if it is on the list of things to migrate, the list is wrong.")

    if memory_first_here:
        print()
        print("   *** AN ENGINE THAT KEEPS ITS DATA IN MEMORY IS RUNNING HERE ***")
        print("     Redis, Valkey and Dragonfly write to their volume only when")
        print("     persistence is configured. `--save \"\" --appendonly no` is a")
        print("     legitimate and common configuration, and under it the volume")
        print("     is EMPTY: a copy of it is faithful and worthless.")
        print("     For example: a cache with 5000 keys in memory,")
        print("     0 files on the volume. A copy of it reports success and the")
        print("     application starts with 0 keys: comparing the source with the")
        print("     destination cannot catch it, both are empty.")
        for pod, engine in sorted(memory_first_here,
                                  key=lambda item: (item[0]["ns"], item[0]["name"])):
            verdicts = [persistence_switched_off(container)
                        for container in pod["containers"]
                        if engine_for_image(container.get("image"))]
            rdb_off = any(item[0] for item in verdicts)
            aof_off = any(item[1] for item in verdicts)
            spoke = any(item[2] for item in verdicts)
            where = "%s/%s" % (pod["ns"], pod["name"])
            if rdb_off and aof_off:
                print("     %s" % where)
                print("       ITS OWN ARGUMENTS SWITCH BOTH FORMS OF PERSISTENCE")
                print("       OFF. Nothing is ever written to this volume, and")
                print("       nothing will be during the copy either. Migrating it")
                print("       moves an empty directory. THIS IS THE MEASURED CASE.")
            elif rdb_off:
                print("     %s" % where)
                print("       its arguments switch snapshotting off and say nothing")
                print("       about the append-only file. If that is off too — it is")
                print("       in a config file that is not read — the volume is empty.")
            elif spoke:
                print("     %s   persistence is configured in its arguments" % where)
            else:
                print("     %s" % where)
                print("       its arguments say nothing either way: the setting is")
                print("       in a config file inside the image, and reading that")
                print("       means entering the container. ASK, or look at the")
                print("       used size below.")

    blind_ = " (unknown: pods or owners not read)" if one("pods-unread") or one("owners-unread") else ""
    # Operator kinds that are stateful and that no published hook covers. Naming
    # them is the honest half of the section: something is known to be there and
    # have no statement about what it keeps off the volume.
    unclassified = sorted(set(operator["kind"] for operator in OPERATORS
                              if operator["kind"] not in ENGINE_BY_KIND))
    if unclassified:
        print()
        print("   Operators here that no published hook covers: %s"
              % ", ".join(unclassified) + blind_)
        print("     Not a problem and not an all-clear. It means nobody has")
        print("     published what these need before a copy, so ask their owner")
        print("     the same question: is all of the data on the volume?")

    # ── 2. the volume that holds nothing under an application that has been up ──
    print()
    print("-- Volumes with almost nothing in them under a long-lived app --")

    # From the kubelet, per claim, without entering anything: usedBytes is what
    # statfs says, and inodesUsed is the sharper of the two — a filesystem with
    # two inodes in it has a root directory and a lost+found and NO FILES.
    #
    # AND IT IS NOT ALWAYS ABOUT THE CLAIM. On the csi-hostpath driver, for
    # example:
    #
    #   tpr-empty/data     asked 200Mi   kubelet says 115.4 GiB, 56.6 GiB used
    #   tpr-writer/data    asked 200Mi   kubelet says 115.4 GiB, 56.6 GiB used
    #   rehearsal/ledger   asked 1Gi     kubelet says 115.4 GiB, 56.6 GiB used
    #
    # — the NODE's own disk, reported identically for every claim on it,
    # including one that was empty. A volume that is a bind mount out of the
    # node's filesystem has no filesystem of its own for statfs to describe,
    # and the same is true of an ontap-nas-economy qtree, which reports the
    # FlexVol it sits inside.
    #
    # Taken at face value that number says an EMPTY volume is 56 GiB full:
    # the exact false all-clear this section exists to prevent, arriving
    # through the very measurement meant to prevent it. So a figure whose
    # capacity does not match the claim's own is DISCARDED and counted, and
    # the report says the claim could not be measured — which is true.
    USED = {}
    untrusted = []
    nodes_answered = 0
    for text in texts("nodestats"):
        document = as_json(text)
        if not document:
            continue
        nodes_answered += 1
        for pod in (document.get("pods") or []):
            for volume in (pod.get("volume") or []):
                ref = volume.get("pvcRef") or {}
                if not ref.get("name"):
                    continue
                key = (ref.get("namespace") or "", ref["name"])
                asked = (CLAIMS.get(key) or {}).get("bytes")
                reported = volume.get("capacityBytes")
                if asked and reported and reported > asked * 1.5 + 64 * MIB:
                    untrusted.append((key, reported, asked))
                    continue
                USED[key] = {"used": volume.get("usedBytes"),
                             "capacity": volume.get("capacityBytes"),
                             "inodes": volume.get("inodesUsed"),
                             "source": "the kubelet"}

    # And from the array, which knows the used size of the FlexVol behind each
    # claim. Joined through the PV name, because that is the one identifier the
    # claim and Trident's own record certainly share.
    #
    # Only for the drivers where the internalName IS the FlexVol. For the economy
    # drivers it is a qtree or a LUN inside a shared volume and the containing
    # FlexVol is recorded nowhere in Kubernetes — the same limit section F hits,
    # and the same answer: say so rather than report the whole volume's usage as
    # if it belonged to one claim.
    internal_by_pv = {}
    for volume in items("tridentvolumes"):
        config = volume.get("config") or {}
        if config.get("name") and config.get("internalName"):
            internal_by_pv[config["name"]] = config["internalName"]
    array_usage = {}
    for record in (as_json(one("ontap-volumes")).get("records") or []):
        space = record.get("space") or {}
        if record.get("name"):
            array_usage[record["name"]] = (space.get("used"), space.get("size"))
    shared_flexvol = []
    for key, claim in CLAIMS.items():
        if key in USED or not claim["pv"]:
            continue
        internal = internal_by_pv.get(claim["pv"], "")
        if not internal:
            continue
        if "/" in internal:
            shared_flexvol.append(key)
            continue
        used, size = array_usage.get(internal, (None, None))
        if used is not None:
            USED[key] = {"used": used, "capacity": size, "inodes": None,
                         "source": "the array"}


    def verdict(measure):
        """EMPTY, NEARLY EMPTY, or None. None means 'there is data in it'.

        SIXTEEN INODES, not zero and not two. A freshly formatted ext4
        reports eleven in use before anybody has written a single file —
        lost+found, the journal, the resize inode — so `inodesUsed == 0` is
        a test that a genuinely empty volume fails. Sixteen is "no files",
        and it is only ever read together with the bytes.
        """
        used = measure.get("used")
        if used is None:
            return None
        inodes = measure.get("inodes")
        capacity = measure.get("capacity") or 0
        small = used < NEARLY_EMPTY_BYTES or (capacity and used < capacity / 100.0)
        if inodes is not None and inodes <= 16 and small:
            return "EMPTY"
        if used == 0:
            return "EMPTY"
        if small:
            return "NEARLY EMPTY"
        return None


    holder_hours = {}
    for pod in PODS:
        if pod["phase"] != "Running":
            continue
        for claim in pod["claims"]:
            key = (pod["ns"], claim)
            holder_hours[key] = max(holder_hours.get(key, -1.0), pod["hours"])

    engine_claims = {}
    for namespace, pod, name, claim, _evidence, _hours, engine in rows:
        if claim != "-":
            engine_claims[(namespace, claim)] = name

    loud, quiet, block_claims, mode_unknown = [], [], [], []
    for key, measure in sorted(USED.items()):
        claim = CLAIMS.get(key)
        if claim is None:
            # Whether it is a block volume is on the claim. A block volume has
            # no files and no kubelet figure, so nothing is said about this one.
            mode_unknown.append(key)
            continue
        if claim.get("mode") == "Block":
            # A raw device has no filesystem to be empty. Whatever it holds is
            # copied byte for byte, and asking how much of it is used is a
            # question about the guest's filesystem, not about the volume.
            block_claims.append(key)
            continue
        call = verdict(measure)
        if not call:
            continue
        hours = holder_hours.get(key, -1.0)
        inodes = measure.get("inodes")
        line = ("%s/%s   %s of %s%s (%s)"
                % (key[0], key[1], human_bytes(measure.get("used")),
                   human_bytes(measure.get("capacity")),
                   "" if inodes is None else ", %d inodes" % inodes,
                   measure["source"]))
        if key in engine_claims and hours >= MIN_AGE_HOURS:
            loud.append((call, line, engine_claims[key], human_age(hours)))
        else:
            quiet.append((call, line, human_age(hours)))

    if mode_unknown:
        print("   unknown: %d volume(s) whose claim could not be read. Whether they are block" % len(mode_unknown))
        print("   volumes is unknown, so none of them is called empty.")
    if not USED:
        print("   CANNOT SAY — no used size was readable for any claim.")
        if untrusted:
            print("     %d of them WERE answered for, with a figure that is not"
                  % len(untrusted))
            print("     about the claim — see below. Discarded, not reported.")
        print("     The kubelet's statistics need `get nodes/proxy`, which is an")
        print("     administrator's read, and the array was not asked or did not")
        print("     answer. This is NOT 'the volumes have data in them': it is")
        print("     'nobody measured'. Either get that read, re-run with the ONTAP")
        print("     credentials, or ask them for a `du -sh` of each volume — a")
        print("     number this script will not go and take for itself.")
    else:
        if loud:
            print("   *** A DATA ENGINE'S VOLUME IS EMPTY AND ITS POD IS NOT ***")
            for call, line, name, age in sorted(loud):
                print("     %-12s %s   %s, %s" % (call, line, name, age))
            print("     An application that has been serving for days and has")
            print("     written nothing to its volume is not keeping its data")
            print("     there. Copying it will succeed, validate, cut over and")
            print("     report a clean run, and the application will come up with")
            print("     nothing in it. Find out where the data really is BEFORE")
            print("     the window: in memory, on an emptyDir, on a hostPath, or")
            print("     on a second claim nobody mentioned.")
        elif not [key for key in engine_claims if key in USED]:
            print("   %d claim(s) were measurable and NOT ONE of them belongs to"
                  % len(USED))
            print("   a data engine. So this checked nothing about the engines:")
            print("   do not read it as an all-clear about them.")
        elif PODS_UNREAD:
            print("   unknown: the pods could not be read, so how long each volume has been")
            print("   in use is not known and no engine volume is judged.")
        elif not mode_unknown:
            print("   none of the %d engine volume(s) that could be measured is"
                  % len([key for key in engine_claims if key in USED]))
            print("   empty. Checked, not skipped — and it says nothing about")
            print("   the ones that could not be measured, listed below.")
        if quiet:
            print()
            print("   Other claims with almost nothing in them (%d). Not a fault —"
                  % len(quiet))
            print("   most estates have some — but they size the destination and")
            print("   they are the cheapest waves to move first:")
            for call, line, age in sorted(quiet)[:10]:
                print("     %-12s %s   %s" % (call, line, age))
            if len(quiet) > 10:
                print("     ... and %d more" % (len(quiet) - 10))

    if untrusted:
        print()
        print("   %d claim(s) the kubelet answered about with a figure that is"
              % len(untrusted))
        print("   NOT about them, and which was therefore thrown away:")
        for key, reported, asked in sorted(untrusted)[:6]:
            print("     %s/%s   asked for %s, the kubelet describes %s"
                  % (key[0], key[1], human_bytes(asked), human_bytes(reported)))
        if len(untrusted) > 6:
            print("     ... and %d more" % (len(untrusted) - 6))
        print("     A volume that is a directory on the node — local-path,")
        print("     hostPath, csi-hostpath — has no filesystem of its own, so")
        print("     statfs describes the NODE's disk and every claim on it")
        print("     reports the same number. An ontap-nas-economy qtree does")
        print("     the same with the FlexVol it sits in. For example, an")
        print("     empty 200Mi claim can report 56.6 GiB used")
        print("     of 115.4 GiB, as every other claim on that node would.")
        print("     Reporting that would have said a volume was full BECAUSE")
        print("     it is empty. Their used size is unknown; ask the array, or")
        print("     ask them.")

    missing = sorted(key for key in CLAIMS
                     if key not in USED and (CLAIMS[key].get("phase") == "Bound"))
    if missing:
        print()
        overlap = len([key for key, _r, _a in untrusted if key in set(missing)])
        print("   %d bound claim(s) could not be measured at all%s."
              % (len(missing),
                 "" if not overlap else ", %d of them for the reason above" % overlap))
        if shared_flexvol:
            print("     %d of them are a qtree or a LUN inside a shared FlexVol,"
                  % len(shared_flexvol))
            print("     and Kubernetes does not record which volume that is, so")
            print("     the array cannot be asked about them by name either.")
        print("     Their used size is UNKNOWN. It is not zero and it is not the")
        print("     provisioned size.")
    if block_claims:
        print()
        print("   %d raw block claim(s) are excluded from this: a device has no"
              % len(block_claims))
        print("   filesystem to be empty, and it is copied byte for byte anyway.")

    # ── 3. the hooks they already run ───────────────────────────────────────────
    print()
    print("-- Execution hooks the customer has already written --")
    hooks = []
    for text in texts("hooks"):
        for hook in (as_json(text).get("items") or []):
            meta = hook.get("metadata") or {}
            spec = hook.get("spec") or {}
            detail = []
            for field in ("action", "stage", "enabled", "applicationRef"):
                value = spec.get(field)
                if isinstance(value, (str, bool, int)):
                    detail.append("%s=%s" % (field, value))
            hooks.append((meta.get("namespace") or "-", meta.get("name") or "-",
                          hook.get("kind") or "?", " ".join(detail)))
    if hooks:
        print("   *** THEY ALREADY RUN EXECUTION HOOKS ***")
        for namespace, name, kind, detail in sorted(hooks):
            print("     %-18s %-26s %s  %s" % (namespace, name, kind, detail))
        print("     Somebody has already decided that these applications cannot")
        print("     be snapshotted safely without being quiesced first. That")
        print("     decision was made about THEIR data by somebody who knows it.")
        print("     The copy runs none of these. Read the scripts before the")
        print("     window — they say exactly what each application needs — and")
        print("     for anything that cannot be stopped, that reading IS the")
        print("     migration plan for it.")
    elif texts("hooks"):
        print("   none defined, and the resource type exists here — so this was")
        print("   asked and answered, not skipped.")
    else:
        print("   not applicable: no ExecutionHook resource type on this cluster.")
        print("   Ask anyway whether they quiesce anything before their backups.")
        print("   A hook they run outside Kubernetes is the same finding.")

    # ── 4. fsGroup, and ONLY where this migration would change it ───────────────
    #
    # `fsGroupPolicy` is collected in section B against every driver and crossed
    # with nothing, which is how a field that matters twice gets read as if it
    # mattered always. It only matters if the migration CHANGES the group that
    # ends up on the files, and that is two situations and no others:
    #
    #   1. the destination claim is used from a DIFFERENT NAMESPACE on OpenShift,
    #      where the GID is allocated per namespace, so the same pod definition
    #      gets a different fsGroup on the other side; and
    #   2. the source driver and the destination driver declare a DIFFERENT
    #      fsGroupPolicy, so one of them re-owns the files on mount and the other
    #      leaves whatever the copy wrote.
    #
    # Migrating a namespace to itself, between two drivers that agree, nothing
    # happens — and saying it anyway is how a report teaches people to skim.
    print()
    print("-- fsGroup: only where this migration would change it --")

    # It concludes only from what it read: with any of these missing it says
    # which, and nothing else.
    blind = [what for what, failed in (
        ("CSI drivers", "csidrivers" in UNREAD), ("StorageClasses", "storageclasses" in UNREAD),
        ("namespaces", "namespaces" in UNREAD), ("pods", PODS_UNREAD), ("claims", "pvcs" in UNREAD)) if failed]
    not_known = []
    if blind:
        print("   unknown: whether the fsGroup changes. Not read: %s." % ", ".join(blind))
    else:
        policies = {}
        for driver in items("csidrivers"):
            name = (driver.get("metadata") or {}).get("name") or ""
            if name:
                policies[name] = (driver.get("spec") or {}).get("fsGroupPolicy") \
                    or "unset (ReadWriteOnceWithFSType)"
        provisioners = {}
        for storageclass in items("storageclasses"):
            name = (storageclass.get("metadata") or {}).get("name") or ""
            if name:
                provisioners[name] = storageclass.get("provisioner") or ""

        DEST_DRIVER = "csi.trident.netapp.io"
        said_something = False
        in_use = sorted(set(claim["sc"] for claim in CLAIMS.values()
                            if claim.get("phase") == "Bound" and claim.get("sc")))
        if DEST_DRIVER in policies:
            destination = policies[DEST_DRIVER]
            for storageclass in in_use:
                provisioner = provisioners.get(storageclass, "")
                source = policies.get(provisioner)
                if not provisioner:
                    not_known.append("%s (its provisioner is not known)" % storageclass)
                    continue
                if source is None:
                    not_known.append("%s (%s has no CSIDriver object)" % (storageclass, provisioner))
                    continue
                if source == destination:
                    continue
                said_something = True
                print("   %s (%s) declares fsGroupPolicy %s and Trident declares %s."
                      % (storageclass, provisioner, source, destination))
                if source.startswith("None") or destination.startswith("None"):
                    print("     One of the two does NOT let the kubelet set group")
                    print("     ownership on mount. Whatever the copy wrote is final on")
                    print("     that side, and the application arrives at files owned")
                    print("     by a group it may not be in — it starts, and then")
                    print("     cannot read its own data.")
                else:
                    print("     The two sides re-own the files under different rules.")
                    print("     Check one migrated claim's ownership before the wave,")
                    print("     not after it.")
        else:
            print("   Trident's own CSIDriver is not on this cluster, so the")
            print("   destination's fsGroupPolicy cannot be read yet. Compare it with")
            print("   the source drivers in section B once the backend exists.")
            said_something = True

        # OpenShift allocates the GID range per namespace, and a pod that does not
        # pin its own fsGroup is given one out of that range at admission. Moving the
        # application to a claim used from another project therefore changes the
        # group on its files. A pod that DOES pin one keeps it, so this stays quiet
        # for those — which is most charts.
        ranges = {}
        for namespace in items("namespaces"):
            meta = namespace.get("metadata") or {}
            annotations = meta.get("annotations") or {}
            text = annotations.get("openshift.io/sa.scc.supplemental-groups") \
                or annotations.get("openshift.io/sa.scc.uid-range") or ""
            match = re.match(r"^(\d+)[/-](\d+)$", text.split(",")[0].strip())
            if match:
                start, span = int(match.group(1)), int(match.group(2))
                ranges[meta.get("name") or ""] = (start, start + span)

        namespace_derived = []
        for pod in PODS:
            if not pod["claims"] or pod["fsgroup"] is None:
                continue
            window = ranges.get(pod["ns"])
            if not window:
                continue
            if window[0] <= int(pod["fsgroup"]) < window[1]:
                namespace_derived.append((pod["ns"], pod["name"], pod["fsgroup"]))
        if namespace_derived:
            said_something = True
            print("   These pods run with an fsGroup out of their OWN namespace's")
            print("   allocated range, so the group on their files belongs to the")
            print("   namespace and not to the application:")
            for namespace, pod, group in sorted(namespace_derived)[:10]:
                print("     %s/%s   fsGroup=%s" % (namespace, pod, group))
            if len(namespace_derived) > 10:
                print("     ... and %d more" % (len(namespace_derived) - 10))
            print("     IF the destination claim is consumed from a DIFFERENT project,")
            print("     the pod there is allocated a different GID and arrives at")
            print("     files owned by this one. Into the same namespace, nothing")
            print("     changes and there is nothing to do.")
        if not_known:
            print("   unknown: the fsGroup behaviour of %d StorageClass(es) is not known: %s."
                  % (len(not_known), ", ".join(not_known[:6])))
        elif not said_something:
            print("   nothing to say: every source driver agrees with Trident's")
            print("   fsGroupPolicy, and no pod holding a claim takes its group from")
            print("   its namespace. Migrating into the same namespace, ownership is")
            print("   unaffected.")

    # ── 5. where the copy would be hot ──────────────────────────────────────────
    print()
    print("-- WHERE THE COPY WOULD BE HOT --")
    hot = [operator for operator in OPERATORS
           if operator["strategy"] in ("hold-operator", "needs-agreement")]
    owners_unread = one("owners-unread").strip()
    if owners_unread:
        print("   unknown: how each application has to be stopped before its copy, because %s." % owners_unread)
    if not OPERATORS and not owners_unread:
        print("   no operator owns anything that holds a claim, so every")
        print("   application here stops with a scale to zero and every copy is")
        print("   taken cold. This is the best case and it is common.")
    elif not hot and not owners_unread:
        print("   none — every operator found takes its own application down when")
        print("   its custom resource is patched to zero, so every copy can be")
        print("   taken with the engine stopped.")
    elif hot:
        print("   These applications CANNOT be stopped through their own custom")
        print("   resource. Until the controller is held down and the workload")
        print("   scaled underneath it, a copy of their volume is a copy of a")
        print("   running database:")
        for operator in sorted(hot, key=lambda item: (item["ns"], item["kind"])):
            engine = ENGINE_BY_KIND.get(operator["kind"])
            note = engine["name"] if engine else "no published hook"
            extra = ""
            if operator["strategy"] == "needs-agreement":
                extra = "  (+%s other namespace(s) — somebody has to agree)" \
                    % operator["others"]
            print("     %-14s %s/%s   %s%s"
                  % (operator["ns"], operator["kind"], operator["name"], note, extra))
        print("   Everything this section says about flushing, about hooks and")
        print("   about engines that keep their data in memory applies to exactly")
        print("   these namespaces, and to no others.")


try:
    report()
except Exception as _exc:
    fail("%s: %s" % (type(_exc).__name__, _exc))
TP_PY
)

# Everything the program needs, on one stdin, in one pass. Written to no
# file: the two the report promises are the only two, and a section that
# needed a scratch directory on their machine would make that sentence false.
{
  tp_blob engines        printf '%s' "$TP_DATA_ENGINES"
  tp_blob engine-not     printf '%s' "$TP_NOT_THE_ENGINE"
  tp_blob operators      printf '%s' "${TP_OPERATORS_TSV:-}"
  if [ -n "${TP_NS_UNREAD:-}" ]; then
    tp_blob owners-unread  printf '%s' "the claim list could not be read ($TP_NS_UNREAD)"
  elif [ -n "${TP_OWNERS_UNREAD:-}" ]; then
    tp_blob owners-unread  printf '%s' "the owners of some namespaces could not be worked out"
  fi
  tp_blob pods           printf '%s' "$TP_PODS_JSON"
  tp_blob pvcs           $K get pvc -A -o json
  tp_blob namespaces     $K get ns -o json
  tp_blob storageclasses $K get sc -o json
  tp_blob csidrivers     $K get csidrivers -o json
  tp_blob tridentvolumes $K get tridentvolumes -n trident -o json
  for TP_R in $TP_HOOK_RESOURCES; do
    tp_blob hooks        $K get "$TP_R" -A -o json
  done
  # A GET, and nothing else: the kubelet's own statistics summary, which
  # carries usedBytes and inodesUsed for every claim mounted on that node.
  # This is the only way to size a volume from outside the container, and it
  # is why `auth can-i get nodes/proxy` is printed above.
  for TP_N in $TP_STAT_NODES; do
    tp_blob nodestats    $K get --raw "/api/v1/nodes/$TP_N/proxy/stats/summary"
  done
  ${TP_PODS_JSON_OK:-true} || tp_blob pods-unread printf 'yes'
  tp_blob ontap-volumes  tp_ontap_volumes
} | python3 -c "$TP_SECTION_G" || echo "   (no python3 here — section G skipped)"

# ============================================================================
# ── G2. THE MACHINE-READABLE INVENTORY ───────────────────────────────────────
#
# One batch read per resource type (`get <type> -A -o json`, once), each with a
# time limit, and every section records where it came from and, when it could
# not be read, `unknown: forbidden (list pods)` or the like. The process may
# send get / auth can-i / version only, plus a bounded `find` through exec when
# --count-files is given. It never writes to the cluster.
#
# Needs python3, which sections C and F already use. It does not need jq.
tp_inventory() {
  TP_ALL_NODES="${TP_ALL_NODES:-false}" TP_K="$TP_CLI" TP_CTX="$CTX" TP_INV_JSON="$INV_JSON" TP_INV_MD="$INV_MD" \
  TP_NS_FILTER="$NS_FILTER" TP_COUNT_FILES="$TP_COUNT_FILES" TP_READ_TIMEOUT="$TP_READ_TIMEOUT" \
  TP_COUNT_TIMEOUT="${TP_COUNT_TIMEOUT:-60}" TP_COUNT_CAP="${TP_COUNT_CAP:-2000000}" \
  TP_COUNT_MAX_PVCS="${TP_COUNT_MAX_PVCS:-200}" \
  TP_DATA_ENGINES="$TP_DATA_ENGINES" TP_NOT_THE_ENGINE="$TP_NOT_THE_ENGINE" \
  TP_SC_FIELDS="${TP_SC_FIELDS:-}" TP_CLAIM_CONVENTIONS="${TP_CLAIM_CONVENTIONS:-}" TP_REGISTRY_CRDS="$TP_REGISTRY_CRDS" TP_REFUSES_ZERO="$TP_REFUSES_ZERO" TP_CMO_RULE="$TP_CMO_RULE" \
  TP_OUR_OWN_KIND="$TP_OUR_OWN_KIND" TP_OUR_OWN_GROUP="$TP_OUR_OWN_GROUP" \
  TP_OWNERSHIP_CONVENTIONS="$TP_OWNERSHIP_CONVENTIONS" TP_PLATFORM_NAMESPACES="$TP_PLATFORM_NAMESPACES" \
  TP_DEST_SUFFIX="${DEST_SUFFIX:--tp-dest}" TP_CSV="$CSV" \
  python3 - <<'TP_INV_PY'
import collections
import concurrent.futures
import datetime
import json
import os
import re
import subprocess
import sys
import time
import urllib.parse

# ── tp-pre inventory: the machine-readable half of tp-pre.sh ────────────────
# Read-only. The only verbs this process may send are get, auth (can-i) and
# version; exec only with --count-files, and only a bounded `find`.
K = os.environ.get("TP_K", "kubectl")
OUT_JSON = os.environ["TP_INV_JSON"]
OUT_MD = os.environ["TP_INV_MD"]
CTX = os.environ.get("TP_CTX", "")
READ_TIMEOUT = int(os.environ.get("TP_READ_TIMEOUT", "300") or 300)
NS_FILTER = [n for n in os.environ.get("TP_NS_FILTER", "").replace(",", " ").split() if n]
COUNT_FILES = os.environ.get("TP_COUNT_FILES", "false") == "true"
COUNT_TIMEOUT = int(os.environ.get("TP_COUNT_TIMEOUT", "60") or 60)
COUNT_CAP = int(os.environ.get("TP_COUNT_CAP", "2000000") or 2000000)
COUNT_MAX = int(os.environ.get("TP_COUNT_MAX_PVCS", "200") or 200)
DATA_ENGINES = os.environ.get("TP_DATA_ENGINES", "")
NOT_ENGINE = os.environ.get("TP_NOT_THE_ENGINE", "exporter|operator")
REGISTRY_CRDS = os.environ.get("TP_REGISTRY_CRDS", "")
CMO_RULE = dict(p.split("=", 1) for p in os.environ.get("TP_CMO_RULE", "").split(";") if "=" in p)
OUR_OWN = (os.environ.get("TP_OUR_OWN_KIND", ""), os.environ.get("TP_OUR_OWN_GROUP", ""))
REFUSES_ZERO = set((os.environ.get("TP_REFUSES_ZERO", "")).split("|"))
IS_TTY = False

ACCESS = {"ReadWriteOnce": "RWO", "ReadWriteMany": "RWX", "ReadOnlyMany": "ROX", "ReadWriteOncePod": "RWOP"}
TIB = 1024 ** 4
GIB = 1024 ** 3
BIG_PVC_BYTES = TIB
MANY_FILES = 1000000
WARN_PCT, OVER_PCT = 70, 80

READ_VERBS = ("get", "auth", "version", "api-resources")
# The shim of the whole script, when there is one: it answers from what was
# already read. K stays the name written as the origin of each section.
KC_FILE = os.environ.get("TP_KC_FILE", "")
CLIENT = [sys.executable, "-I", KC_FILE] if KC_FILE else [K]


def say(msg):
    print(msg, flush=True)


class Forbidden(Exception):
    pass


def kc(args, timeout):
    """The ONLY door to the cluster. A verb that writes does not get through."""
    verb = args[0]
    if verb == "exec":
        ok = (COUNT_FILES and len(args) > 8 and args[-3:-1] == ["sh", "-c"]
              and re.match(r"^\{ find '[^']*' -xdev -type f; echo \"rc=\$\?\" >&2; \} \| head -n \d+ \| wc -l$", args[-1]) is not None)
        if not ok:
            raise Forbidden("exec is only for the bounded find of --count-files")
    elif verb not in READ_VERBS:
        raise Forbidden("this collector is read-only; refused: %s" % verb)
    try:
        p = subprocess.run(CLIENT + args, stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           universal_newlines=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return 124, "", "timeout"
    except OSError as exc:
        return 127, "", str(exc)
    return p.returncode, p.stdout, p.stderr


SECTIONS = collections.OrderedDict()


def sec(name, origin, status, reason=""):
    SECTIONS[name] = {"origin": origin, "status": status}
    if reason:
        SECTIONS[name]["reason"] = reason


def explain(err, what, timeout):
    low = (err or "").lower()
    if err == "timeout":
        return "unknown: timeout after %ss (%s)" % (timeout, what)
    if "forbidden" in low:
        return "unknown: forbidden (%s)" % what
    if "unauthorized" in low:
        return "unknown: unauthorized (%s)" % what
    first = (err or "").strip().splitlines()[:1]
    return "unknown: error (%s): %s" % (what, first[0][:160] if first else "no message")


def is_absent(err):
    low = (err or "").lower()
    return ("doesn't have a resource type" in low
            or "the server could not find the requested resource" in low
            or "no matches for kind" in low)


class Res:
    def __init__(self, status, items=None, reason="", text=""):
        self.status = status          # ok | absent | unknown
        self.items = items or []
        self.reason = reason
        self.text = text

    @property
    def ok(self):
        return self.status == "ok"

    def say(self, absent_text):
        if self.status == "absent":
            return absent_text
        return self.reason


_STEP = [0, 0]


def progress(what):
    _STEP[0] += 1
    say("   [%2d] %s" % (_STEP[0], what))


def parse_items(out):
    data = json.loads(out)
    if isinstance(data, dict) and isinstance(data.get("items"), list):
        return data["items"]
    if isinstance(data, dict) and data.get("kind"):
        return [data]
    raise ValueError("not a list")


def kget(name, resource, cluster=False, ns=None, jsonpath=None, label=None):
    """One batch read: `get <resource> -A -o json`, once per type."""
    args = ["get", resource]
    if ns:
        args += ["-n", ns]
    elif not cluster:
        args += ["-A"]
    args += ["-o", jsonpath if jsonpath else "json"]
    what = "list %s" % resource if not ns else "get %s" % resource
    origin = "%s %s" % (K, " ".join(args))
    progress(label or origin)
    rc, out, err = kc(args, READ_TIMEOUT)
    if rc != 0:
        if is_absent(err):
            sec(name, origin, "absent", "not installed (the API has no such resource type)")
            return Res("absent", reason="not installed")
        if "forbidden" in (err or "").lower() and NS_FILTER and not cluster and not ns:
            return kget_by_namespace(name, resource, jsonpath, origin)
        reason = explain(err, what, READ_TIMEOUT)
        sec(name, origin, "unknown", reason)
        return Res("unknown", reason=reason)
    if jsonpath:
        sec(name, origin, "ok")
        return Res("ok", text=out)
    try:
        items = parse_items(out)
    except ValueError:
        reason = "unknown: unparseable output (%s)" % what
        sec(name, origin, "unknown", reason)
        return Res("unknown", reason=reason)
    sec(name, origin, "ok")
    return Res("ok", items)


PAGE = int(os.environ.get("TP_PAGE_SIZE", "500") or 500)


def kpaged(name, resource, path, kind, trim=None, query=""):
    """A list read page by page (limit/continue), each page trimmed before it is
    kept, so a large cluster is never one JSON document in memory. When the raw
    path is not served or is refused, the ordinary `get` answers instead."""
    origin = "%s get --raw %s?limit=%d" % (K, path, PAGE)
    items, cont, pages = [], "", 0
    if not NS_FILTER:
        while True:
            url = "%s?limit=%d%s" % (path, PAGE, query)
            if cont:
                url += "&continue=" + urllib.parse.quote(cont, safe="")
            rc, out, err = kc(["get", "--raw", url], READ_TIMEOUT)
            if rc != 0:
                break
            try:
                data = json.loads(out)
                page = data["items"]
            except (ValueError, KeyError, TypeError):
                break
            for o in page:
                o.setdefault("kind", kind)
                items.append(trim(o) if trim else o)
            pages += 1
            cont = (data.get("metadata") or {}).get("continue") or ""
            if not cont:
                progress("%s  (%d page(s), %d item(s))" % (origin, pages, len(items)))
                sec(name, origin, "ok")
                return Res("ok", items)
    res = kget(name, resource)
    if res.ok:
        for o in res.items:
            o.setdefault("kind", kind)
        if trim:
            res.items = [trim(o) for o in res.items]
    return res


def kget_by_namespace(name, resource, jsonpath, origin):
    items, text, bad = [], "", []
    for ns in NS_FILTER:
        args = ["get", resource, "-n", ns, "-o", jsonpath if jsonpath else "json"]
        rc, out, err = kc(args, READ_TIMEOUT)
        if rc != 0:
            bad.append(explain(err, "list %s -n %s" % (resource, ns), READ_TIMEOUT))
            continue
        if jsonpath:
            text += out
        else:
            try:
                items += parse_items(out)
            except ValueError:
                bad.append("unknown: unparseable output (list %s -n %s)" % (resource, ns))
    if bad and not items and not text:
        sec(name, origin + " (per namespace)", "unknown", bad[0])
        return Res("unknown", reason=bad[0])
    sec(name, origin + " (per namespace: -A was forbidden)", "ok",
        "partial: " + bad[0] if bad else "")
    return Res("ok", items, text=text)


def kraw(name, path, what):
    args = ["get", "--raw", path]
    origin = "%s get --raw %s" % (K, path)
    progress(origin)
    rc, out, err = kc(args, READ_TIMEOUT)
    if rc != 0:
        if is_absent(err) or "not found" in (err or "").lower():
            sec(name, origin, "absent", "not installed")
            return Res("absent", reason="not installed")
        reason = explain(err, what, READ_TIMEOUT)
        sec(name, origin, "unknown", reason)
        return Res("unknown", reason=reason)
    try:
        data = json.loads(out)
    except ValueError:
        reason = "unknown: unparseable output (%s)" % what
        sec(name, origin, "unknown", reason)
        return Res("unknown", reason=reason)
    sec(name, origin, "ok")
    return Res("ok", [data])


# ── small parsers ───────────────────────────────────────────────────────────
_Q = re.compile(r"^([0-9]*\.?[0-9]+)(?:[eE]([+-]?[0-9]+))?([A-Za-z]*)$")
_U = {"": 1, "k": 10 ** 3, "K": 10 ** 3, "M": 10 ** 6, "G": 10 ** 9, "T": 10 ** 12,
      "P": 10 ** 15, "E": 10 ** 18, "Ki": 1024, "Mi": 1024 ** 2, "Gi": 1024 ** 3,
      "Ti": 1024 ** 4, "Pi": 1024 ** 5, "Ei": 1024 ** 6, "m": 0.001}


def qty(value):
    """A Kubernetes quantity as a number, or None when it is not one."""
    if value is None:
        return None
    m = _Q.match(str(value).strip())
    if not m or m.group(3) not in _U:
        return None
    num = float(m.group(1))
    if m.group(2):
        num *= 10 ** int(m.group(2))
    return num * _U[m.group(3)]


def cpu_m(value):
    n = qty(value)
    return None if n is None else int(round(n * 1000))


def human(nbytes):
    if not isinstance(nbytes, (int, float)):
        return str(nbytes)
    for unit, size in (("TiB", TIB), ("GiB", GIB), ("MiB", 1024 ** 2)):
        if nbytes >= size:
            return "%.1f %s" % (nbytes / size, unit)
    return "%d B" % nbytes


def meta(o):
    return o.get("metadata") or {}


def labels(o):
    return meta(o).get("labels") or {}


def annos(o):
    return meta(o).get("annotations") or {}


def key(o):
    return (meta(o).get("namespace") or "", meta(o).get("name") or "")


def redact_url(url):
    """Repository URLs may carry credentials in the userinfo. Never keep them."""
    if not isinstance(url, str):
        return url
    m = re.match(r"^([a-zA-Z][a-zA-Z0-9+.-]*://)([^/@\s]*)@", url)
    if m and m.group(1).lower() in ("ssh://", "git+ssh://") and ":" not in m.group(2):
        return url      # ssh://<login>@host is a login name, not a secret
    return re.sub(r"^([a-zA-Z][a-zA-Z0-9+.-]*://)[^/@\s]*@", r"\1", url)


# ── tp-pre blobs: what is kept from Argo CD and the workloads ───────────────
# Nothing here is a blacklist. Each object is rebuilt from a list of the fields
# the guide needs, and anything that carries free text (Helm values, plugin
# env, parameters, generator elements) goes through scrub_obj, which keeps a
# value ONLY when its key names storage, persistence or a volume claim and does
# not look like a credential. Everything else becomes REDACTED. Secrets are
# never read, and annotations are dropped except a short list of prefixes.
REDACTED = "<redacted>"
STORAGE_KEY = re.compile(r"storage[-_.]?class|persist|volumeclaim|pvc|claim|storage|volume|accessmode|mountpath", re.I)
STORAGE_LEAF = {"size", "enabled", "class", "type", "accessmode", "accessmodes", "existingclaim", "mountpath"}
SECRET_KEY = re.compile(r"pass|secret|token|key|cred|auth|cert|private|bearer|salt|dsn|conn|session|cookie|signature", re.I)
# Exact keys, never a prefix: any key can be written under a domain.
ANNO_KEEP = frozenset((
    "argocd.argoproj.io/tracking-id", "argocd.argoproj.io/sync-wave", "argocd.argoproj.io/sync-options",
    "argocd.argoproj.io/hook", "argocd.argoproj.io/compare-options", "meta.helm.sh/release-name",
    "meta.helm.sh/release-namespace", "cluster-autoscaler.kubernetes.io/safe-to-evict", "sidecar.istio.io/inject",
    "linkerd.io/inject", "backup.velero.io/backup-volumes", "backup.velero.io/backup-volumes-excludes"))
MAX_STR = 300


def safe_url(value):
    """Userinfo and token-like query parameters removed from anything URL-shaped."""
    if not isinstance(value, str):
        return value
    out = redact_url(value)
    out = re.sub(r"([?&;](?:token|access_token|private_token|password|passwd|pwd|secret|key|apikey|api_key|sig|signature)=)[^&;\s]*",
                 r"\1" + REDACTED, out, flags=re.I)
    return out if len(out) <= MAX_STR else out[:MAX_STR] + "..."


def keep_key(path):
    leaf = str(path[-1]) if path else ""
    if not leaf or SECRET_KEY.search(leaf):
        return False
    if any(str(p_).lower().endswith(("labels", "annotations")) for p_ in path[:-1]):
        return False
    if STORAGE_KEY.search(leaf):
        return True
    return leaf.lower() in STORAGE_LEAF and any(STORAGE_KEY.search(str(p)) for p in path[:-1])


def scalar_keep(value, path):
    if value is None:
        return None
    if keep_key(path):
        return safe_url(value) if isinstance(value, str) else value
    return REDACTED


def scrub_obj(node, path=()):
    path = list(path)
    if isinstance(node, dict):
        out = collections.OrderedDict()
        for k, v in node.items():
            p = path + [str(k)]
            out[k] = scrub_obj(v, p) if isinstance(v, (dict, list)) else scalar_keep(v, p)
        return out
    if isinstance(node, list):
        if all(not isinstance(x, (dict, list)) for x in node):
            return [scalar_keep(x, path) if x is not None else None for x in node]
        return [scrub_obj(x, path) for x in node]
    return scalar_keep(node, path)


def scrub_namevalue(items):
    """[{name, value|string|array|map}]: the value stays only if the NAME says storage."""
    out = []
    for it in items if isinstance(items, list) else []:
        if not isinstance(it, dict):
            continue
        name = str(it.get("name", ""))
        # "persistence.labels.team" is judged by its parts, as values are.
        ok = (not SECRET_KEY.search(name)) and keep_key(re.split(r"(?<!\\)\.", name))
        row = collections.OrderedDict([("name", name)])
        for k, v in it.items():
            if k == "name":
                continue
            if ok and not isinstance(v, (dict, list)):
                row[k] = safe_url(v) if isinstance(v, str) else v
            else:
                row[k] = REDACTED
        out.append(row)
    return out


_YKEY = re.compile(r"^(?P<ind>\s*)(?P<dash>(?:-\s+)*)(?P<key>[^\s:#'\"{\[][^:#]*?):(?:\s+(?P<val>.*))?$")


def scrub_yaml_text(text):
    """Helm values as text. Line based, standard library only. Lines it cannot
    place are dropped and never copied. A value survives only under a storage key."""
    out, stack, skip = [], [], None
    for raw in str(text).splitlines():
        if not raw.strip() or raw.lstrip().startswith("#") or raw.strip() in ("---", "..."):
            continue
        ind = len(raw) - len(raw.lstrip(" "))
        if skip is not None:
            if ind > skip:
                continue
            skip = None
        m = _YKEY.match(raw)
        s = raw.strip()
        if s.startswith("- ") and not m:
            val = s[2:].strip()
            while stack and stack[-1][0] >= ind:
                stack.pop()
            parent = [k for _, k in stack]
            keepv = parent and keep_key(parent) and ":" not in val and not val.startswith(("{", "[", "|", ">"))
            out.append("%s- %s" % (" " * ind, safe_url(val.strip("'\"")) if keepv else REDACTED))
            continue
        if not m:
            continue
        eff = ind + len(m.group("dash"))
        key = m.group("key").strip().strip("'\"")
        val = (m.group("val") or "").strip()
        while stack and stack[-1][0] >= eff:
            stack.pop()
        path = [k for _, k in stack] + [key]
        pad = " " * ind + m.group("dash")
        if val == "" or val.startswith("&") and len(val.split()) == 1:
            out.append("%s%s:" % (pad, key))
            stack.append((eff, key))
        elif val[0] in "|>":
            out.append("%s%s: %s" % (pad, key, REDACTED))
            skip = eff
        elif val[0] in "{[":
            out.append("%s%s: %s" % (pad, key, REDACTED))
        else:
            v = val.split(" #")[0].strip().strip("'\"")
            out.append("%s%s: %s" % (pad, key, safe_url(v) if keep_key(path) else REDACTED))
    return "\n".join(out)


def plain(node):
    """Structure copied as is, only URLs cleaned and long strings cut."""
    if isinstance(node, dict):
        return collections.OrderedDict((k, plain(v)) for k, v in node.items())
    if isinstance(node, list):
        return [plain(x) for x in node]
    return safe_url(node) if isinstance(node, str) else node


def pick(d, names):
    return collections.OrderedDict((k, plain(d[k])) for k in names if isinstance(d, dict) and k in d)


def meta_view(o, with_labels=True):
    m = meta(o)
    out = collections.OrderedDict()
    for k in ("name", "namespace", "creationTimestamp", "deletionTimestamp", "finalizers"):
        if m.get(k) is not None:
            out[k] = m[k]
    if with_labels and m.get("labels"):
        out["labels"] = plain(m["labels"])
    an = {k: v for k, v in (m.get("annotations") or {}).items() if k in ANNO_KEEP}
    if an:
        out["annotations"] = plain(an)
    if m.get("ownerReferences"):
        out["ownerReferences"] = [pick(r, ("apiVersion", "kind", "name", "controller")) for r in m["ownerReferences"]]
    return out


def ints_of(d):
    return collections.OrderedDict((k, v) for k, v in (d or {}).items()
                                   if isinstance(v, int) and not isinstance(v, bool))


def source_view(s):
    out = collections.OrderedDict()
    if not isinstance(s, dict):
        return out
    if "repoURL" in s:
        out["repoURL"] = safe_url(s["repoURL"])
    out.update(pick(s, ("path", "chart", "targetRevision", "ref", "name")))
    h = s.get("helm")
    if isinstance(h, dict):
        hv = pick(h, ("releaseName", "valueFiles", "skipCrds", "passCredentials", "ignoreMissingValueFiles",
                      "version", "namespace", "kubeVersion", "apiVersions"))
        if "values" in h:
            hv["values"] = scrub_yaml_text(h["values"]) if isinstance(h["values"], str) else scrub_obj(h["values"])
        if "valuesObject" in h:
            hv["valuesObject"] = scrub_obj(h["valuesObject"])
        if "parameters" in h:
            hv["parameters"] = scrub_namevalue(h["parameters"])
        if "fileParameters" in h:
            hv["fileParameters"] = [pick(x, ("name", "path")) for x in h["fileParameters"] if isinstance(x, dict)]
        for k in h:
            if k not in hv and k not in ("values", "valuesObject", "parameters", "fileParameters"):
                hv[k] = scrub_obj(h[k], [k])
        out["helm"] = hv
    k = s.get("kustomize")
    if isinstance(k, dict):
        kv = pick(k, ("namePrefix", "nameSuffix", "namespace", "version", "forceCommonLabels",
                      "forceCommonAnnotations", "images", "replicas"))
        for kk in k:
            if kk not in kv:
                kv[kk] = scrub_obj(k[kk], [kk])
        out["kustomize"] = kv
    d = s.get("directory")
    if isinstance(d, dict):
        dv = pick(d, ("recurse", "include", "exclude"))
        j = d.get("jsonnet")
        if isinstance(j, dict):
            dv["jsonnet"] = collections.OrderedDict([("libs", plain(j.get("libs"))),
                                                     ("tlas", scrub_namevalue(j.get("tlas"))),
                                                     ("extVars", scrub_namevalue(j.get("extVars")))])
        out["directory"] = dv
    p = s.get("plugin")
    if isinstance(p, dict):
        out["plugin"] = collections.OrderedDict([("name", p.get("name")), ("env", scrub_namevalue(p.get("env"))),
                                                 ("parameters", scrub_namevalue(p.get("parameters")))])
    for kk in s:
        if kk not in out and kk not in ("helm", "kustomize", "directory", "plugin"):
            out[kk] = scrub_obj(s[kk], [kk])
    return out


# Sync options are a list of strings anybody can write into: only the ones Argo
# CD defines are copied.
KNOWN_SYNC = re.compile(r"^(CreateNamespace|PruneLast|ApplyOutOfSyncOnly|ServerSideApply|Replace|RespectIgnoreDifferences|"
                        r"FailOnSharedResource|Validate|SkipDryRunOnMissingResource|Prune|Delete|Force)=(true|false|confirm)$|"
                        r"^PrunePropagationPolicy=(foreground|background|orphan)$")


def sync_options(value):
    return [o if isinstance(o, str) and KNOWN_SYNC.match(o) else "<omitted>" for o in value or []]


def app_spec_view(spec):
    spec = spec if isinstance(spec, dict) else {}
    out = collections.OrderedDict()
    out["project"] = spec.get("project")
    if "source" in spec:
        out["source"] = source_view(spec["source"])
    if "sources" in spec:
        out["sources"] = [source_view(x) for x in spec["sources"] or []]
    dest = spec.get("destination") or {}
    out["destination"] = collections.OrderedDict([("server", safe_url(dest.get("server"))), ("name", dest.get("name")),
                                                  ("namespace", dest.get("namespace"))])
    pol = spec.get("syncPolicy")
    if isinstance(pol, dict):
        pv = pick(pol, ("automated", "retry"))
        if "syncOptions" in pol:
            pv["syncOptions"] = sync_options(pol["syncOptions"])
        if "managedNamespaceMetadata" in pol:
            pv["managedNamespaceMetadata"] = scrub_obj(pol["managedNamespaceMetadata"])
        out["syncPolicy"] = pv
    if "ignoreDifferences" in spec:
        # A jq expression is the customer's own code: only how many there are.
        out["ignoreDifferences"] = []
        for x in spec["ignoreDifferences"] or []:
            row = pick(x, ("group", "kind", "name", "namespace", "jsonPointers", "managedFieldsManagers"))
            if isinstance(x, dict) and x.get("jqPathExpressions"):
                row["jqPathExpressions_count"] = len(x["jqPathExpressions"])
            out["ignoreDifferences"].append(row)
    if "info" in spec:
        out["info"] = scrub_namevalue(spec["info"])
    out.update(pick(spec, ("revisionHistoryLimit",)))
    return out


def app_view(a):
    st = a.get("status") or {}
    return collections.OrderedDict([
        ("metadata", meta_view(a)),
        ("spec", app_spec_view(a.get("spec"))),
        ("status", collections.OrderedDict([
            ("sync", pick(st.get("sync") or {}, ("status", "revision"))),
            ("health", pick(st.get("health") or {}, ("status",))),
            ("sourceType", st.get("sourceType")), ("sourceTypes", st.get("sourceTypes")),
            ("reconciledAt", st.get("reconciledAt")),
            ("operationState", pick(st.get("operationState") or {}, ("phase", "startedAt", "finishedAt"))),
            ("resources", [collections.OrderedDict(
                [("group", r.get("group")), ("kind", r.get("kind")), ("namespace", r.get("namespace")),
                 ("name", r.get("name")), ("status", r.get("status")),
                 ("health", (r.get("health") or {}).get("status")), ("hook", r.get("hook"))])
                for r in st.get("resources") or [] if isinstance(r, dict)]),
            ("conditions", [pick(c, ("type", "lastTransitionTime")) for c in st.get("conditions") or [] if isinstance(c, dict)]),
            ("history", [pick(h, ("id", "revision", "deployedAt")) for h in st.get("history") or [] if isinstance(h, dict)]),
        ])),
    ])


GEN_URL = ("repoURL", "url", "apiURL")
GEN_SAFE = ("revision", "path", "pathParamPrefix", "requeueAfterSeconds", "namespace", "name", "exclude",
            "recursive", "labels", "project", "owner", "repo", "branch", "selector", "matchLabels",
            "matchExpressions", "operator", "mergeKeys", "limit")


def gen_view(g):
    """Generators. Structure and locations are kept, free-form parameters are scrubbed."""
    if isinstance(g, list):
        return [gen_view(x) for x in g]
    if not isinstance(g, dict):
        return plain(g)
    out = collections.OrderedDict()
    for k, v in g.items():
        if k in GEN_URL:
            out[k] = safe_url(v)
        elif k == "template":
            out[k] = template_view(v)
        elif k == "labels" and isinstance(v, list):
            out[k] = [REDACTED for _ in v]
        elif k in ("elements", "values", "params", "parameters", "input"):
            out[k] = scrub_obj(v, [k])
        elif isinstance(v, (dict, list)):
            out[k] = gen_view(v)
        elif k in GEN_SAFE:
            out[k] = plain(v)
        else:
            out[k] = scrub_obj(v, [k])
    return out


def template_view(t):
    t = t if isinstance(t, dict) else {}
    return collections.OrderedDict([("metadata", meta_view(t)), ("spec", app_spec_view(t.get("spec")))])


def appset_view(s):
    spec = s.get("spec") or {}
    sp = collections.OrderedDict()
    sp["goTemplate"] = spec.get("goTemplate")
    sp["generators"] = [gen_view(g) for g in spec.get("generators") or []]
    sp["template"] = template_view(spec.get("template"))
    if "templatePatch" in spec:
        sp["templatePatch"] = REDACTED
    pol = spec.get("syncPolicy")
    if isinstance(pol, dict):
        sp["syncPolicy"] = pick(pol, ("preserveResourcesOnDeletion", "applicationsSync"))
    if "strategy" in spec:
        sp["strategy"] = scrub_obj(spec["strategy"])
    st = s.get("status") or {}
    return collections.OrderedDict([
        ("metadata", meta_view(s)), ("spec", sp),
        ("status", collections.OrderedDict([
            ("conditions", [pick(c, ("type", "status")) for c in st.get("conditions") or [] if isinstance(c, dict)]),
            ("applicationStatus", [pick(x, ("application", "status")) for x in st.get("applicationStatus") or [] if isinstance(x, dict)]),
        ])),
    ])


def project_view(p):
    spec = p.get("spec") or {}
    # Descriptions are free text, and a role names people and groups.
    sp = pick(spec, ("sourceNamespaces", "clusterResourceWhitelist", "clusterResourceBlacklist",
                     "namespaceResourceWhitelist", "namespaceResourceBlacklist", "orphanedResources"))
    sp["syncWindows"] = [pick(w, ("schedule", "duration", "kind", "applications", "namespaces", "clusters",
                                  "manualSync", "timeZone", "andOperator"))
                         for w in spec.get("syncWindows") or [] if isinstance(w, dict)]
    sp["sourceRepos"] = [safe_url(x) for x in spec.get("sourceRepos") or []]
    sp["destinations"] = [collections.OrderedDict([("server", safe_url(d.get("server"))), ("name", d.get("name")),
                                                   ("namespace", d.get("namespace"))])
                          for d in spec.get("destinations") or [] if isinstance(d, dict)]
    sp["roles_count"] = len(spec.get("roles") or [])
    sp["signature_keys_count"] = len(spec.get("signatureKeys") or [])
    return collections.OrderedDict([("metadata", meta_view(p)), ("spec", sp)])


def pod_spec_view(ps):
    ps = ps if isinstance(ps, dict) else {}
    out = pick(ps, ("nodeSelector", "serviceAccountName", "hostNetwork", "hostPID", "priorityClassName", "schedulerName",
                    "terminationGracePeriodSeconds", "runtimeClassName", "tolerations", "topologySpreadConstraints", "affinity"))
    sc = ps.get("securityContext")
    if isinstance(sc, dict):
        out["securityContext"] = pick(sc, ("runAsUser", "runAsGroup", "fsGroup", "fsGroupChangePolicy", "runAsNonRoot",
                                           "supplementalGroups"))
    vols = []
    for v in ps.get("volumes") or []:
        if not isinstance(v, dict):
            continue
        kinds = [k for k in v if k != "name"]
        e = collections.OrderedDict([("name", v.get("name")), ("type", kinds[0] if kinds else None)])
        pvc = v.get("persistentVolumeClaim")
        if isinstance(pvc, dict):
            e["claimName"] = pvc.get("claimName")
        eph = (v.get("ephemeral") or {}).get("volumeClaimTemplate") if isinstance(v.get("ephemeral"), dict) else None
        if isinstance(eph, dict):
            e["storageClassName"] = (eph.get("spec") or {}).get("storageClassName")
        vols.append(e)
    out["volumes"] = vols
    for field in ("containers", "initContainers"):
        rows = []
        for c in ps.get(field) or []:
            if not isinstance(c, dict):
                continue
            res = c.get("resources") or {}
            rows.append(collections.OrderedDict([
                ("name", c.get("name")), ("image", safe_url(c.get("image"))),
                ("volumeMounts", [pick(m, ("name", "mountPath", "subPath", "readOnly"))
                                  for m in c.get("volumeMounts") or [] if isinstance(m, dict)]),
                ("resources", collections.OrderedDict([(k, plain(res.get(k))) for k in ("requests", "limits") if res.get(k)])),
            ]))
        out[field] = rows
    return out


def vct_view(v):
    sp = v.get("spec") or {}
    return collections.OrderedDict([
        ("name", meta(v).get("name")), ("labels", plain(meta(v).get("labels") or {})),
        ("storageClassName", sp.get("storageClassName")), ("accessModes", sp.get("accessModes")),
        ("storage", ((sp.get("resources") or {}).get("requests") or {}).get("storage")),
        ("volumeMode", sp.get("volumeMode")),
    ])


def tmpl_view(t):
    t = t if isinstance(t, dict) else {}
    out = collections.OrderedDict()
    out["labels"] = plain(meta(t).get("labels") or {})
    an = {k: v for k, v in (meta(t).get("annotations") or {}).items() if k in ANNO_KEEP}
    if an:
        out["annotations"] = plain(an)
    out["spec"] = pod_spec_view(t.get("spec"))
    return out


def workload_view(o):
    spec = o.get("spec") or {}
    st = o.get("status") or {}
    sp = pick(spec, ("replicas", "selector", "serviceName", "podManagementPolicy", "updateStrategy", "strategy",
                     "minReadySeconds", "persistentVolumeClaimRetentionPolicy", "schedule", "suspend",
                     "concurrencyPolicy", "startingDeadlineSeconds", "timeZone", "parallelism", "completions",
                     "backoffLimit", "activeDeadlineSeconds", "ttlSecondsAfterFinished", "completionMode"))
    if "template" in spec:
        sp["template"] = tmpl_view(spec["template"])
    jt = (spec.get("jobTemplate") or {}).get("spec")
    if isinstance(jt, dict):
        sp["jobTemplate"] = collections.OrderedDict([("spec", collections.OrderedDict([
            ("parallelism", jt.get("parallelism")), ("completions", jt.get("completions")),
            ("template", tmpl_view(jt.get("template")))]))])
    if spec.get("volumeClaimTemplates") is not None:
        sp["volumeClaimTemplates"] = [vct_view(v) for v in spec["volumeClaimTemplates"] or [] if isinstance(v, dict)]
    stv = ints_of(st)
    if isinstance(st.get("active"), list):
        stv["active"] = len(st["active"])
    if st.get("lastScheduleTime"):
        stv["lastScheduleTime"] = st["lastScheduleTime"]
    return collections.OrderedDict([("kind", o.get("kind")), ("metadata", meta_view(o)), ("spec", sp), ("status", stv)])


def hpa_view(o):
    return collections.OrderedDict([("metadata", meta_view(o)),
                                    ("spec", pick(o.get("spec") or {}, ("scaleTargetRef", "minReplicas", "maxReplicas", "metrics", "behavior"))),
                                    ("status", ints_of(o.get("status")))])


def pdb_view(o):
    return collections.OrderedDict([("metadata", meta_view(o)),
                                    ("spec", pick(o.get("spec") or {}, ("minAvailable", "maxUnavailable", "selector", "unhealthyPodEvictionPolicy"))),
                                    ("status", ints_of(o.get("status")))])


def blob_of(res, view, source):
    """ok | not-installed | unknown are three different answers, never one empty list."""
    out = collections.OrderedDict([("source", source)])
    if res.ok:
        out["status"] = "ok"
        out["count"] = len(res.items)
        out["items"] = [view(x) for x in res.items]
    elif res.status == "absent":
        out["status"] = "not-installed"
        out["reason"] = "the API has no such resource type"
        out["items"] = []
    else:
        out["status"] = "unknown"
        out["reason"] = res.reason
        out["items"] = []
    return out


def group_of(api_version):
    api_version = api_version or ""
    return api_version.split("/")[0] if "/" in api_version else ""


# ── 0. identity, version, permissions ───────────────────────────────────────
inv = collections.OrderedDict()
inv["schema"] = "tp-pre-inventory/1"
inv["generated"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
inv["context"] = CTX
inv["client"] = K
inv["namespace_filter"] = NS_FILTER or "all"
inv["count_files"] = COUNT_FILES

say("-- Full inventory (machine-readable), read-only --")

# kube-system UID: the licence fingerprint
progress("%s get namespace kube-system" % K)
rc, out, err = kc(["get", "namespace", "kube-system", "-o", "json"], 60)
ksuid = None
if rc == 0:
    try:
        ksuid = meta(json.loads(out)).get("uid")
    except ValueError:
        ksuid = None
    if ksuid:
        sec("kube_system", "%s get namespace kube-system -o json" % K, "ok")
    else:
        sec("kube_system", "%s get namespace kube-system" % K, "unknown",
            "unknown: unparseable output (get namespaces/kube-system)")
else:
    sec("kube_system", "%s get namespace kube-system -o json" % K, "unknown",
        explain(err, "get namespaces/kube-system", 60))
inv["license"] = {
    "kube_system_uid": ksuid or SECTIONS["kube_system"].get("reason"),
    "origin": SECTIONS["kube_system"]["origin"],
    "note": "the licence fingerprint; issue the licence for this value before arriving",
}

progress("%s version -o json" % K)
rc, out, err = kc(["version", "-o", "json"], 60)
k8s_version = None
if rc == 0:
    try:
        k8s_version = (json.loads(out).get("serverVersion") or {}).get("gitVersion")
    except ValueError:
        k8s_version = None
if not k8s_version:
    r = kraw("k8s_version", "/version", "get /version")
    if r.ok:
        k8s_version = r.items[0].get("gitVersion")
if k8s_version:
    sec("k8s_version", "%s version -o json" % K, "ok")
else:
    sec("k8s_version", "%s version -o json" % K, "unknown", "unknown: server version not returned")


def can_i(verb, resource, all_ns):
    # "nodes --subresource=proxy", never "nodes/proxy": kubectl reads that as
    # the node called "proxy" and answers for `get nodes`.
    args = ["auth", "can-i", verb] + resource.split() + (["-A"] if all_ns else [])
    rc, out, err = kc(args, 60)
    ans = (out or "").strip().splitlines()[:1]
    ans = ans[0] if ans else ""
    if ans in ("yes", "no"):
        return ans
    return "unknown: %s" % ((err or ans or "no answer").strip().splitlines() or ["no answer"])[0][:100]


PERMS = [
    ("get namespaces/kube-system (licence fingerprint)", "get", "namespaces/kube-system", "none"),
    ("list persistentvolumeclaims -A", "list", "persistentvolumeclaims", None),
    ("list pods -A", "list", "pods", None),
    ("list persistentvolumes", "list", "persistentvolumes", "none"),
    ("list storageclasses", "list", "storageclasses.storage.k8s.io", "none"),
    ("list volumesnapshotclasses", "list", "volumesnapshotclasses.snapshot.storage.k8s.io", "none"),
    ("list customresourcedefinitions", "list", "customresourcedefinitions.apiextensions.k8s.io", "none"),
    ("list nodes", "list", "nodes", "none"),
    ("get nodes/proxy (used bytes, inodes, node disk)", "get", "nodes --subresource=proxy", "none"),
    ("list nodes.metrics.k8s.io (metrics API)", "list", "nodes.metrics.k8s.io", "none"),
    ("list statefulsets -A", "list", "statefulsets.apps", None),
    ("list applications.argoproj.io -A", "list", "applications.argoproj.io", None),
    ("list applicationsets.argoproj.io -A", "list", "applicationsets.argoproj.io", None),
    ("list appprojects.argoproj.io -A", "list", "appprojects.argoproj.io", None),
    ("list deployments.apps -A", "list", "deployments.apps", None),
    ("list daemonsets.apps -A", "list", "daemonsets.apps", None),
    ("list cronjobs.batch -A", "list", "cronjobs.batch", None),
    ("list jobs.batch -A", "list", "jobs.batch", None),
    ("list horizontalpodautoscalers.autoscaling -A", "list", "horizontalpodautoscalers.autoscaling", None),
    ("list poddisruptionbudgets.policy -A", "list", "poddisruptionbudgets.policy", None),
    ("create pods/exec (only for --count-files)", "create", "pods --subresource=exec", None),
]
perms = []
for label, verb, res, scope in PERMS:
    progress("%s auth can-i %s %s" % (K, verb, res))
    ans = can_i(verb, res, scope is None)
    perms.append({"check": label, "answer": ans,
                  "origin": "%s auth can-i %s %s" % (K, verb, res)})
inv["permissions"] = perms

# ── 1. the batch reads, once per type ───────────────────────────────────────
R = {}
R["pvc"] = kpaged("pvc", "persistentvolumeclaims", "/api/v1/persistentvolumeclaims", "PersistentVolumeClaim")
R["pv"] = kget("pv", "persistentvolumes", cluster=True)
R["sc"] = kget("storageclasses", "storageclasses.storage.k8s.io", cluster=True)
POD_KEEP = (("metadata", ("name", "namespace", "labels", "annotations", "ownerReferences")),
            ("spec", ("nodeName", "volumes", "containers", "initContainers", "imagePullSecrets", "affinity",
                      "nodeSelector", "topologySpreadConstraints", "hostNetwork")),
            ("status", ("phase", "podIP", "conditions")))


def slim_pod(p):
    """Only what the inventory reads of a pod: a large cluster has tens of
    thousands of them in memory at once."""
    out = {"kind": "Pod"}
    for part, keys in POD_KEEP:
        have = p.get(part) or {}
        out[part] = {k: have[k] for k in keys if k in have}
    for field in ("containers", "initContainers"):
        if field in out["spec"]:
            out["spec"][field] = [{k: c[k] for k in ("name", "image", "volumeMounts", "resources", "command", "args", "env",
                                                     "envNames", "envSkipped") if k in c}
                                  for c in out["spec"][field] or []]
    if out["status"].get("conditions"):
        out["status"]["conditions"] = [c for c in out["status"]["conditions"] if c.get("type") == "Ready"]
    return out


def shared(pairs):
    """One string for each key and short value: parsed a pod at a time, every
    pod would otherwise carry its own copy of them."""
    return {sys.intern(k): (sys.intern(v) if isinstance(v, str) and len(v) < 80 else v) for k, v in pairs}


def pods_read():
    """The pods from the shim's cache, one line at a time: never the whole list
    as one text and one document at once."""
    cache = os.environ.get("TP_CACHE_DIR", "")
    path = os.path.join(cache, "lists", "pods", "all.json")
    if KC_FILE and cache and os.path.exists(os.path.join(cache, "lists", "pods", "ok")) and not NS_FILTER:
        progress("%s get pods -A -o json" % K)
        items = []
        with open(path, "rb") as fh:
            fh.readline()
            for line in fh:
                line = line.strip().rstrip(b",")
                if line and line != b"]}":
                    items.append(slim_pod(json.loads(line.decode("utf-8"), object_pairs_hook=shared)))
        sec("pods", "%s get pods -A -o json" % K, "ok")
        return Res("ok", items)
    res = kget("pods", "pods")
    if res.ok:
        res.items = [slim_pod(p) for p in res.items]
    return res


R["pods"] = pods_read()
R["deploy"] = kpaged("deployments", "deployments.apps", "/apis/apps/v1/deployments", "Deployment")
R["sts"] = kpaged("statefulsets", "statefulsets.apps", "/apis/apps/v1/statefulsets", "StatefulSet")
R["ds"] = kget("daemonsets", "daemonsets.apps")
R["rs"] = kget("replicasets", "replicasets.apps")
R["job"] = kget("jobs", "jobs.batch")
R["cronjob"] = kget("cronjobs", "cronjobs.batch")
R["nodes"] = kget("nodes", "nodes", cluster=True)
R["vsc"] = kget("volumesnapshotclasses", "volumesnapshotclasses.snapshot.storage.k8s.io", cluster=True)
R["csidriver"] = kget("csidrivers", "csidrivers.storage.k8s.io", cluster=True)
R["crd"] = kget("crds", "customresourcedefinitions.apiextensions.k8s.io", cluster=True,
                jsonpath='jsonpath={range .items[*]}{.metadata.name}{"\\t"}{.spec.group}{"\\t"}{.spec.names.kind}{"\\t"}{.spec.versions[*].name}{"\\t"}{.metadata.labels.app\\.kubernetes\\.io/version}{"\\t"}{.spec.scope}{"\\n"}{end}',
                label="get customresourcedefinitions (names only)")
R["csv"] = kget("olm_csv", "clusterserviceversions.operators.coreos.com",
                jsonpath='jsonpath={range .items[*]}{.metadata.namespace}{"\\t"}{.metadata.name}{"\\t"}{.spec.version}{"\\t"}{.status.phase}{"\\t"}{.status.reason}{"\\t"}{.spec.customresourcedefinitions.owned[*].kind}{"\\t"}{.spec.customresourcedefinitions.owned[*].name}{"\\n"}{end}',
                label="get clusterserviceversions (names and versions only)")
R["namespaces"] = kget("namespaces", "namespaces", cluster=True)
R["services"] = kget("services", "services")
R["ingress"] = kget("ingresses", "ingresses.networking.k8s.io")
R["routes"] = kget("routes", "routes.route.openshift.io")
R["apps"] = kget("argo_applications", "applications.argoproj.io")
R["appsets"] = kget("argo_applicationsets", "applicationsets.argoproj.io")
R["argocd_cr"] = kget("argo_argocd_cr", "argocds.argoproj.io")
R["appprojects"] = kget("argo_appprojects", "appprojects.argoproj.io")
R["hpa"] = kget("horizontalpodautoscalers", "horizontalpodautoscalers.autoscaling")
R["pdb"] = kget("poddisruptionbudgets", "poddisruptionbudgets.policy")
R["velero"] = kget("velero_schedules", "schedules.velero.io")
R["scheduledbackups"] = kget("cnpg_scheduled_backups", "scheduledbackups.postgresql.cnpg.io")
R["snapshots"] = kget("volume_snapshots", "volumesnapshots.snapshot.storage.k8s.io")
R["datasources"] = kget("data_sources", "datasources.cdi.kubevirt.io")
R["importcrons"] = kget("data_import_crons", "dataimportcrons.cdi.kubevirt.io")
R["dc"] = kget("deploymentconfigs", "deploymentconfigs.apps.openshift.io")
R["rc"] = kget("replicationcontrollers", "replicationcontrollers")
for _k, _n in (("DeploymentConfig", "dc"), ("ReplicationController", "rc")):
    for _o in R[_n].items if R[_n].ok else []:
        _o.setdefault("kind", _k)
R["events"] = kpaged("pvc_events", "events", "/api/v1/events", "Event",
                     query="&fieldSelector=involvedObject.kind%3DPersistentVolumeClaim")
R["fx_ks"] = kget("flux_kustomizations", "kustomizations.kustomize.toolkit.fluxcd.io")
R["fx_hr"] = kget("flux_helmreleases", "helmreleases.helm.toolkit.fluxcd.io")
R["fx_git"] = kget("flux_gitrepositories", "gitrepositories.source.toolkit.fluxcd.io")
R["fx_oci"] = kget("flux_ocirepositories", "ocirepositories.source.toolkit.fluxcd.io")
R["fx_bucket"] = kget("flux_buckets", "buckets.source.toolkit.fluxcd.io")
R["fx_helmrepo"] = kget("flux_helmrepositories", "helmrepositories.source.toolkit.fluxcd.io")
R["tbc"] = kget("trident_tbc", "tridentbackendconfigs.trident.netapp.io")
R["tbe"] = kget("trident_backends", "tridentbackends.trident.netapp.io")
R["tver"] = kget("trident_versions", "tridentversions.trident.netapp.io")
R["scc"] = kget("openshift_scc", "securitycontextconstraints.security.openshift.io", cluster=True)
R["cv"] = kget("openshift_clusterversion", "clusterversions.config.openshift.io", cluster=True)
R["proxy"] = kget("openshift_proxy", "proxies.config.openshift.io", cluster=True)
R["imgcfg"] = kget("openshift_image_config", "images.config.openshift.io", cluster=True)
R["idms"] = kget("openshift_image_mirrors", "imagedigestmirrorsets.config.openshift.io", cluster=True)
R["icsp"] = kget("openshift_icsp", "imagecontentsourcepolicies.operator.openshift.io", cluster=True)
R["metrics"] = kraw("metrics_api", "/apis/metrics.k8s.io/v1beta1/nodes", "get nodes.metrics.k8s.io")
R["secapi"] = kraw("openshift_security_api", "/apis/security.openshift.io/v1", "get security.openshift.io/v1")


def L(name):
    return R[name].items if R[name].ok else []


# ── what a read that failed cannot be allowed to say ────────────────────────
# A value built from a read that failed comes out empty, and empty reads as
# "none", "no" or 0. One rule, applied to what is written and only there (the
# counting above uses the values as they are): in a field that depends on a
# read that failed, anything empty becomes `unknown` with the reads by name. A
# value that was found stays.
READ_GROUPS = {
    "who": ("pvc", "pods", "deploy", "sts", "ds", "rs", "job", "cronjob", "crd", "dc", "rc"),
    "pods": ("pods",),
    "git": ("apps", "appsets", "argocd_cr", "fx_ks", "fx_hr", "fx_git", "fx_oci", "fx_bucket", "fx_helmrepo"),
    "sc": ("sc",),
    "pv": ("pv",),
    "provisioner": ("sc", "pv"),
    "smb": ("pv", "sc", "csidriver"),
    "backend": ("tbc", "tbe", "sc"),
    "olm": ("csv",),
    "snap": ("snapshots", "vsc"),
    "stats": ("nodes",),
    "services": ("services",),
}
# Read straight from the claim, or computed from its name.
OWN_FIELDS = {"namespace", "name", "claim", "phase", "requested_bytes", "capacity_bytes", "used_bytes", "used_note",
              "storage_class", "storageClass", "access_modes", "accessModes", "volume_mode", "volumeMode", "volume",
              "pv", "size", "labels", "annotations", "inodes_used", "file_count", "platform",
              "destination_name_note", "destNameNote"}
FIELD_GROUPS = dict(
    [(k, ("git", "who")) for k in ("gitops", "helm_release", "helmRelease", "argo_repo", "argo_path", "argoRepo",
                                   "argoPath", "git_repo", "git_path", "gitRepo", "gitPath", "storage_class_set_in",
                                   "storageClassSetIn")]
    + [(k, ("pods",)) for k in ("pod", "mounted", "mounted_by", "images", "pod_controller")]
    + [(k, ("who", "olm")) for k in ("olm_csv", "olmCsv")]
    + [("fsType", ("sc",)), ("reclaim_policy", ("pv",)), ("provisioner", ("provisioner",)), ("smb", ("smb",))]
    + [(k, ("backend",)) for k in ("trident_backend", "tridentBackend")]
    + [("snapshots", ("snap",)), ("used_source", ("stats",)), ("inodes_source", ("stats",))]
    + [(k, ("services", "who", "pv")) for k in ("serves_claims", "servesClaims")])


LOOSE = [None]     # whether the claim being written has no known owner, None for a list


def owner_known(row):
    workload = str(row.get("workload", row.get("holder", "")))
    operator = row.get("owner", {}).get("operator", "") if isinstance(row.get("owner"), dict) else row.get("operator", "")
    return any("/" in str(x) and not str(x).startswith(("none", "unknown")) for x in (workload, operator))


def needs_custom(row):
    """Whether a refused custom type can change what is said about this claim:
    nothing else says whose it is, or the refused type is its owner's."""
    if not owner_known(row):
        return True
    refused = set(CUSTOM_REFUSED) | {c["kind"] for c in crds if c["name"] in CR_UNREAD}
    if not refused:
        return False
    owner = row.get("owner") if isinstance(row.get("owner"), dict) else row
    mine = [str(owner.get("operator", "")), str(row.get("workload", row.get("holder", ""))),
            str(row.get("custom_resource", row.get("customResource", "")))]
    return any(x.partition("/")[0] in refused for x in mine)


def not_read(*groups):
    """`unknown: ... not read` for the reads of these groups that failed, or None."""
    names = [n for g in groups for n in READ_GROUPS[g] if n in R and R[n].status == "unknown"]
    if "who" in groups:
        # The types swept for "who names this claim" matter only where nothing
        # else says whose the claim is: this claim, or for a list any claim.
        if LOOSE[0] if LOOSE[0] is not None else any(needs_custom(r) for r in rows):
            names += sorted(CUSTOM_REFUSED)
            if CR_UNREAD:
                names.append("%d custom resource type(s)" % len(CR_UNREAD))
    if "stats" in groups and STATS_ERR:
        names.append("nodes/proxy")
    if not names:
        return None
    return "unknown: %s not read%s" % (", ".join(names[:4]), " and more" if len(names) > 4 else "")


def is_nothing(v):
    if isinstance(v, str):
        return v.strip().lower() in ("", "-", "0", "no", "false", "n/a") or v.startswith("none")
    return v is None or v is False or v == 0 or v == [] or v == {}


def masked(value, field):
    """`value` of `field`, with what was not read said instead of nothing."""
    if field in OWN_FIELDS:
        return value
    if isinstance(value, dict) and value:
        # A nested "namespace" or "name" is not the claim's own.
        # With the operator known, "not supported" is what the product's list says.
        op_kind = str(value.get("operator", "")).partition("/")[0]
        kept = {"operator_supported"} if "/" in str(value.get("operator", "")) and op_kind not in SUP_KINDS else set()
        kept |= {"named_by", "in_text", "namers_unread"}        # names only: what was not read has its own field
        return collections.OrderedDict((k, v if str(k).startswith("_") or k in kept
                                        else masked(v, k if k in FIELD_GROUPS else field))
                                       for k, v in value.items())
    why = not_read(*FIELD_GROUPS.get(field, ("who",)))
    if why and is_nothing(value):
        return why
    if why and isinstance(value, list):
        return [masked(x, field) if isinstance(x, dict) else x for x in value]
    return value


# Columns that are a conclusion about a claim rather than a value read off it.
CONCLUDED = {"holder", "ownerKind", "fromTemplate", "cutover", "claimState", "createdBy", "controlChain", "certainty",
             "evidence", "route", "operator", "operatorSupported", "olmCsv", "gitops", "helmRelease",
             "storageClassSetIn", "argoRepo", "argoPath", "gitRepo", "gitPath", "customResource", "application",
             "applicationType", "servesClaims", "copyOf", "leader", "pod_controller"}


def not_trident(storage_class):
    """The classes were read and this one is not Trident's: its claims have no
    backend, whatever else could not be read."""
    return R["sc"].ok and (SC.get(storage_class) or {}).get("provisioner") != "csi.trident.netapp.io"


def masked_inventory(inv):
    """The inventory as it is written: copies where something had to be said.
    `inv` and the rows keep their values, which the summary still counts with."""
    out = collections.OrderedDict(inv)
    if isinstance(out.get("pvcs"), list):
        written_rows = []
        for r in out["pvcs"]:
            LOOSE[0] = needs_custom(r)
            written_rows.append(collections.OrderedDict((k, v if k.startswith("_") else masked(v, k))
                                                        for k, v in r.items()))
        LOOSE[0] = None
        out["pvcs"] = written_rows
        for written_, row_ in zip(out["pvcs"], inv["pvcs"]):
            if "trident_backend" in row_ and not_trident(row_.get("storage_class")):
                written_["trident_backend"] = row_["trident_backend"]
        for row_ in out["pvcs"]:
            LOOSE[0] = needs_custom(row_)
            why_ = not_read("who", "git")
            if why_:
                row_["not_read"] = why_
        LOOSE[0] = None

    def section(holder, name):
        """A copy of holder[name], put in its place."""
        if isinstance(holder.get(name), dict):
            holder[name] = collections.OrderedDict(holder[name])
            return holder[name]
        return None

    def say_for(holder, key, *groups):
        why = not_read(*groups) if holder is not None else None
        if why and is_nothing(holder.get(key)):
            holder[key] = why

    operators = section(out, "operators")
    say_for(operators, "owning_claims", "who")
    if operators is not None and isinstance(operators.get("owning_claims"), list):
        operators["owning_claims"] = [collections.OrderedDict(x) for x in operators["owning_claims"]]
        for owned in operators["owning_claims"]:
            if owned.get("kind") in SUP_KINDS:      # otherwise "no" is what the list says
                say_for(owned, "supported", "who")
    say_for(operators, "unsupported_owning_claims", "who")
    say_for(section(out, "smb"), "claims", "smb")
    network = section(out, "network")
    lost = [n for n in ("idms", "icsp") if n in R and R[n].status == "unknown"]
    if network is not None and lost and is_nothing(network.get("image_mirror_rules")):
        network["image_mirror_rules"] = "unknown: %s not read" % ", ".join(lost)
    gitops = section(out, "gitops")
    argo = section(gitops, "argocd") if gitops is not None else None
    if argo is not None:
        say_for(argo, "argo_namespaces", "git")
        if isinstance(argo.get("applicationsets"), list):
            argo["applicationsets"] = [collections.OrderedDict(x) for x in argo["applicationsets"]]
            for one_set in argo["applicationsets"]:
                say_for(one_set, "generated_applications", "git")
    if isinstance(out.get("applications"), list):
        out["applications"] = [collections.OrderedDict(x) for x in out["applications"]]
        for app_ in out["applications"]:
            say_for(app_, "replication_facts", "who")
    # A section that is a list built from objects: with one of them unread, the
    # list itself may be short or grouped wrongly, and the file says which.
    partial = collections.OrderedDict()
    for name, groups in (("applications", ("who", "git", "services")), ("open_questions", ("who", "git", "services")),
                         ("operators", ("who", "olm")), ("gitops", ("who", "git")), ("blobs", ("who", "git")),
                         ("statefulsets_with_volume_claim_templates", ("who",))):
        why = not_read(*groups)
        if why:
            partial[name] = why
    if partial:
        out["not_read"] = partial
    return out


# ── 2. who holds what: pods, workloads, owners ──────────────────────────────
SUPPORTED = []   # (kind, resource, group)
for pair in REGISTRY_CRDS.split(";"):
    if "=" not in pair:
        continue
    kind, res = pair.split("=", 1)
    grp = res.split(".", 1)[1] if "." in res else None
    SUPPORTED.append((kind, res, grp))
SUP_KINDS = {k for k, _, _ in SUPPORTED}

OBJ = {}
for kind, rname in (("Deployment", "deploy"), ("StatefulSet", "sts"), ("DaemonSet", "ds"),
                    ("ReplicaSet", "rs"), ("Job", "job"), ("CronJob", "cronjob"),
                    ("DeploymentConfig", "dc"), ("ReplicationController", "rc")):
    for o in L(rname):
        OBJ[(kind,) + key(o)] = o
# A pod can own a pod: the hotplug pod of a VM disk (hp-volume-*) is owned by
# the virt-launcher pod, which is owned by the VirtualMachineInstance.
for o in L("pods"):
    OBJ[("Pod",) + key(o)] = o

CORE_GROUPS = ("", "apps", "batch", "apps.openshift.io")
WORKLOAD_KINDS = ("Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob", "DeploymentConfig",
                  "VirtualMachineInstance", "VirtualMachine")


def owner_of(o):
    refs = meta(o).get("ownerReferences") or []
    for r in refs:
        if r.get("controller"):
            return r
    return refs[0] if refs else None


CUSTOM_OBJ = {}   # (kind, group, namespace) -> {name: object}, or None when unreadable
CUSTOM_ALL = {}      # (kind, group) -> {namespace: {name: object}} read once, None when refused
CUSTOM_REFUSED = set()   # kinds whose list was refused or failed (not merely absent)
GAPS = {}         # id(object) -> why the owner chain above it could not be followed
CHAIN_READ_KINDS = ("Deployment", "StatefulSet", "DaemonSet", "ReplicaSet", "Job", "CronJob")


def custom_owner(ref, ns):
    """The object a custom-resource ownerReference points to, or None.

    An operator often puts an intermediate between the pod and the resource
    the user wrote (a pod set, a replica group). One namespaced list per
    (kind, group, namespace), read once. Read-only, through kc()."""
    kind, grp = ref.get("kind"), group_of(ref.get("apiVersion"))
    ck = (kind, grp, ns)
    if ck not in CUSTOM_OBJ:
        found = None
        # One read of the kind for the whole cluster, split here: asking each
        # namespace would be one request per namespace.
        if (kind, grp) not in CUSTOM_ALL:
            CUSTOM_ALL[(kind, grp)] = None
            rc, out, err = kc(["get", "%s.%s" % (kind, grp), "-A", "-o", "json"], READ_TIMEOUT)
            if rc == 0:
                try:
                    split = collections.defaultdict(dict)
                    for i in parse_items(out):
                        split[meta(i).get("namespace")][meta(i).get("name")] = i
                    CUSTOM_ALL[(kind, grp)] = split
                except ValueError:
                    pass
        if CUSTOM_ALL[(kind, grp)] is not None:
            CUSTOM_OBJ[ck] = CUSTOM_ALL[(kind, grp)].get(ns, {})
            return (CUSTOM_OBJ[ck] or {}).get(ref.get("name"))
        rc, out, err = kc(["get", "%s.%s" % (kind, grp), "-n", ns, "-o", "json"], READ_TIMEOUT)
        if rc == 0:
            try:
                found = {meta(i).get("name"): i for i in parse_items(out)}
            except ValueError:
                found = None
        if found is None and not is_absent(err):
            CUSTOM_REFUSED.add(kind)
        CUSTOM_OBJ[ck] = found
    return (CUSTOM_OBJ[ck] or {}).get(ref.get("name"))


def chain_of(o):
    """pod -> ReplicaSet -> Deployment -> custom resource, as far as it is readable.

    It climbs through custom resources too, until it reaches a kind of the
    catalogue (SUP_KINDS) or something it cannot read."""
    out, seen, ns = [], set(), meta(o).get("namespace") or ""
    cur = o
    for _ in range(6):
        ref = owner_of(cur)
        if not ref:
            break
        k = (ref.get("kind"), ns, ref.get("name"))
        grp = group_of(ref.get("apiVersion"))
        out.append({"kind": ref.get("kind"), "name": ref.get("name"), "group": grp})
        if k in seen:
            break
        seen.add(k)
        if k in OBJ:
            cur = OBJ[k]
        elif (ref.get("kind"), grp) == OUR_OWN:
            break   # the product's own: the chain ends here, and there is nothing above it to read
        elif grp not in CORE_GROUPS and ref.get("kind") not in SUP_KINDS:
            nxt = custom_owner(ref, ns)
            if nxt is None:
                # Said, not silent: the owner above this one was not read, so
                # nobody may call the claim operator-free.
                GAPS[id(o)] = "%s/%s could not be read" % (ref.get("kind"), ref.get("name"))
                break
            cur = nxt
        else:
            if grp in CORE_GROUPS and ref.get("kind") in CHAIN_READ_KINDS:
                GAPS[id(o)] = "%s/%s was not in the %s list" % (
                    ref.get("kind"), ref.get("name"), ref.get("kind"))
            break
    return out, cur


VM_KIND, VM_GROUP = "VirtualMachine", "kubevirt.io"
HAVE_VM = True   # set from the CRD list in section 5; True while that list is unread


def vms_of(ns):
    """{name: VirtualMachine} of one namespace, read once; {} without KubeVirt."""
    if not HAVE_VM:
        return {}
    custom_owner({"kind": VM_KIND, "apiVersion": VM_GROUP + "/v1", "name": ""}, ns)
    return CUSTOM_OBJ.get((VM_KIND, VM_GROUP, ns)) or {}


def vm_of_claim(pvc, ns, name):
    """The VirtualMachine whose disk this claim is, running or not, or None.

    Two ways: a VM's own spec.template.spec.volumes names the claim
    (persistentVolumeClaim.claimName, or dataVolume.name: the claim of a
    DataVolume carries its name), or the claim belongs to a DataVolume that a
    VM owns (dataVolumeTemplates). A DataVolume no VM owns or names is not
    a VM disk."""
    vms = vms_of(ns)
    for vname in sorted(vms):
        vspec = ((vms[vname].get("spec") or {}).get("template") or {}).get("spec") or {}
        for v in vspec.get("volumes") or []:
            if name in ((v.get("persistentVolumeClaim") or {}).get("claimName"),
                        (v.get("dataVolume") or {}).get("name")):
                return vms[vname]
    for ref in (pvc.get("metadata") or {}).get("ownerReferences") or []:
        if ref.get("kind") != "DataVolume":
            continue
        dv = custom_owner(ref, ns)
        up = owner_of(dv) if dv else None
        if up and up.get("kind") == VM_KIND and up.get("name") in vms:
            return vms[up["name"]]
    return None


TRACK = re.compile(r"^(?:(?P<appns>[^_:]+)_)?(?P<app>[^:]+):")


def gitops_of(*objs):
    """Who reconciles this object: Argo CD, Flux, Helm, an operator, or nobody."""
    for o in objs:
        if not o:
            continue
        a, lab = annos(o), labels(o)
        tid = a.get("argocd.argoproj.io/tracking-id")
        if tid:
            m = TRACK.match(tid)
            return {"manager": "argocd", "app": m.group("app") if m else tid,
                    "app_namespace": (m.group("appns") if m else None), "via": "tracking-id annotation"}
        if lab.get("argocd.argoproj.io/instance"):
            return {"manager": "argocd", "app": lab["argocd.argoproj.io/instance"], "via": "instance label"}
        for ctl, ks in (("flux-kustomization", "kustomize.toolkit.fluxcd.io/name"),
                        ("flux-helmrelease", "helm.toolkit.fluxcd.io/name")):
            if lab.get(ks):
                return {"manager": ctl, "app": lab[ks],
                        "app_namespace": lab.get(ks.replace("/name", "/namespace")), "via": "flux label"}
    for o in objs:
        if not o:
            continue
        a, lab = annos(o), labels(o)
        if a.get("meta.helm.sh/release-name") or lab.get("app.kubernetes.io/managed-by") == "Helm":
            return {"manager": "helm", "app": a.get("meta.helm.sh/release-name", "unknown"),
                    "via": "helm annotation"}
    for o in objs:
        if not o:
            continue
        hit = APP_OF.get((o.get("kind"), meta(o).get("namespace"), meta(o).get("name")))
        if hit:
            return {"manager": "argocd", "app": hit[1], "app_namespace": hit[0], "via": "Application status.resources"}
    for o in objs:
        if o and labels(o).get("app.kubernetes.io/instance"):
            return {"manager": "nobody", "via": "only the label app.kubernetes.io/instance=%s, which is not proof of Argo CD"
                    % labels(o)["app.kubernetes.io/instance"]}
    return {"manager": "nobody", "via": "no tracking annotation or label found"}


# ── who manages a claim: operator, GitOps, Helm, and the route ──────────────
# READ-ONLY and from objects this collector already reads (pods, workloads,
# the Applications and ClusterServiceVersions lists, the claim itself): no
# new verb, no new resource type. What cannot be read is `unknown: <why>`,
# never an empty cell and never "none".
DEST_SUFFIX = os.environ.get("TP_DEST_SUFFIX", "-tp-dest") or "-tp-dest"
MAX_LABEL = 63
SHORT_SUFFIXES = ("-tp", "-t", "-d")
PLATFORM_NAMED = set((os.environ.get("TP_PLATFORM_NAMESPACES", "")).split("|")) - {""}
OWN_CONV = []   # (kind, resource to confirm it with, label carrying its name, required labels)
for _w in os.environ.get("TP_OWNERSHIP_CONVENTIONS", "").split():
    _f = _w.split("|")
    if len(_f) >= 3 and _f[0]:
        OWN_CONV.append((_f[0], _f[1], _f[2], _f[3] if len(_f) > 3 else ""))
CONV_CACHE = {}   # (resource, name, namespace) -> (exists, why not known)


def is_platform(ns):
    return ns in PLATFORM_NAMED or ns == "openshift" or ns.startswith(("openshift-", "kube-"))


def kind_is_supported(kind, group):
    for k, _res, grp in SUPPORTED:
        if k == kind and (grp is None or grp == group):
            return True
    return False


def dest_name_note(name):
    """When the destination claim name would pass 63 characters: say so and name the
    --suffix that fits. The same sentence the product prints for a name that is too long."""
    if len(name) + len(DEST_SUFFIX) <= MAX_LABEL:
        return "-"
    prefix = "destination name %s%s is %d characters, over %d. " % (
        name, DEST_SUFFIX, len(name) + len(DEST_SUFFIX), MAX_LABEL)
    for cand in SHORT_SUFFIXES:
        if cand != DEST_SUFFIX and len(name) + len(cand) <= MAX_LABEL:
            return prefix + ("Use --suffix %s (the longest of these claims is %d characters, "
                             "so its destination would be %d)." % (cand, len(name), len(name) + len(cand)))
    return prefix + ("No --suffix can make the longest of these claims (%d characters) fit in %d: "
                     "its own name is too long." % (len(name), MAX_LABEL))


CLAIM_CONV = []
for _w in os.environ.get("TP_CLAIM_CONVENTIONS", "").split():
    _f = _w.split("|")
    if len(_f) >= 3 and _f[0]:
        CLAIM_CONV.append((_f[0], _f[1], _f[2], _f[3] if len(_f) > 3 else ""))


def conv_operator(ns, objs, conventions=None):
    """An operator that manages a workload by label and owns it by no ownerReference.
    Confirmed by reading the custom resource it names. -> (cr or None, why unknown or None)"""
    why = None
    for kind, res, namelabel, req in (OWN_CONV if conventions is None else conventions):
        need = [r.split("=", 1) for r in req.split(",") if r]
        for o in objs:
            lab = labels(o)
            if not all(len(n) == 2 and lab.get(n[0]) == n[1] for n in need):
                continue
            name = lab.get(namelabel) or ""
            if not name:
                continue
            ck = (res, name, ns)
            if ck not in CONV_CACHE:
                rc, out, err = kc(["get", res, name, "-n", ns, "-o", "name"], READ_TIMEOUT)
                low = (err or "").lower()
                if rc == 0:
                    CONV_CACHE[ck] = (True, None)
                elif is_absent(err) or "notfound" in low.replace(" ", ""):
                    CONV_CACHE[ck] = (False, None)
                else:
                    CONV_CACHE[ck] = (False, explain(err, "get %s/%s" % (res, name), READ_TIMEOUT))
            exists, bad = CONV_CACHE[ck]
            if exists:
                grp = next((g for k, _r, g in SUPPORTED if k == kind), None)
                return {"kind": kind, "group": grp or "", "name": name,
                        "via": "label %s" % namelabel}, None
            why = why or bad
    return None, why


def helm_of(objs):
    for o in objs:
        if not o:
            continue
        a, lab = annos(o), labels(o)
        if a.get("meta.helm.sh/release-name"):
            return a["meta.helm.sh/release-name"]
        if lab.get("app.kubernetes.io/managed-by") == "Helm":
            return lab.get("app.kubernetes.io/instance") or "unknown: managed by Helm, the release name is not on the object"
    return None


def csv_of(kind, group):
    """The OLM ClusterServiceVersion that owns this custom resource kind."""
    if not R["csv"].ok:
        return "unknown: %s" % R["csv"].say("the ClusterServiceVersion list was not read").replace("unknown: ", "")
    hit = [x for x in csvs if csv_owns(x, kind, group)]
    if hit:
        return "%s %s (%s)" % (hit[0]["name"], hit[0]["version"], hit[0]["namespace"])
    return "none"


def cmo_evidence(namespace, kind, api_version="", metadata=None):
    """Why this custom resource is the Cluster Monitoring Operator's: a list of
    reasons, empty when it is not. The same rule as the product's own
    evidence function
    (the group is required; then the namespace, the managed-by label or an
    ownerReference to the operator), read from TP_CMO_RULE."""
    if not CMO_RULE or kind not in CMO_RULE.get("kinds", "").split(","):
        return []
    group = api_version.rsplit("/", 1)[0] if "/" in (api_version or "") else ""
    if group != CMO_RULE.get("group"):
        return []
    metadata = metadata or {}
    reasons = []
    if namespace in CMO_RULE.get("namespaces", "").split(","):
        reasons.append("namespace %s" % namespace)
    lk, _, lv = CMO_RULE.get("label", "=").partition("=")
    if (metadata.get("labels") or {}).get(lk) == lv:
        reasons.append("label %s=%s" % (lk, lv))
    for ref in metadata.get("ownerReferences") or []:
        if ref.get("name") == CMO_RULE.get("manager"):
            reasons.append("owned by %s" % CMO_RULE.get("manager"))
            break
    return reasons


def cmo_manager(cr, ns):
    """The chain above a custom resource of the Cluster Monitoring Operator, or
    None. The custom resource is read (read-only, once per kind and namespace)
    for the label and the ownerReference the rule also looks at."""
    if not cr or cr.get("kind") not in CMO_RULE.get("kinds", "").split(","):
        return None
    api = "%s/v1" % (cr.get("group") or "")
    obj = custom_owner({"kind": cr["kind"], "apiVersion": api, "name": cr["name"]}, ns)
    why = cmo_evidence(ns, cr["kind"], api, meta(obj) if obj else None)
    if not why:
        return None
    return collections.OrderedDict([
        ("operator", "Cluster Monitoring Operator"),
        ("deployment", CMO_RULE.get("manager")),
        ("chain", "%s/%s -> Cluster Monitoring Operator -> ClusterVersion" % (cr["kind"], cr["name"])),
        ("evidence", why)])


def owner_of_claim(pvc, ns, name, pods, s_owner, owner_cr, objs_for_git, wl, gaps, vm_running=False):
    """The columns that say who manages this claim."""
    def bare(why):
        return why[len("unknown: "):] if why.startswith("unknown: ") else why
    unread = None
    if gaps:
        unread = "could not follow the owner chain: %s" % gaps[0]
    elif s_owner is None and not R["pods"].ok:
        unread = bare(R["pods"].reason)
    elif not pods and s_owner is None and not owner_cr:
        unread = holder_unread()
    # The product's own resource is not an operator that manages the claim: the row is
    # still listed, but the owner columns do not name it (same rule as the
    # operator section, by kind AND group).
    if owner_cr and (owner_cr["kind"], owner_cr["group"]) == OUR_OWN:
        owner_cr = None
    cr, conv_why = owner_cr, None
    if cr is None and unread is None:
        cr, conv_why = conv_operator(ns, [o for o in objs_for_git if o][1:])
    manager = cmo_manager(cr, ns) if cr is not None else None
    if cr is not None:
        operator = "%s/%s" % (cr["kind"], cr["name"])
        if manager:
            operator += " (reconciled by the %s)" % manager["operator"]
        if kind_is_supported(cr["kind"], cr.get("group") or ""):
            supported = "yes"
        elif gaps:
            supported = "unknown"
        else:
            supported = "no"
        olm = csv_of(cr["kind"], cr.get("group") or "")
    elif unread is not None:
        operator, supported, olm = "unknown: %s" % unread, "unknown", "unknown"
    elif conv_why:
        operator, supported, olm = "unknown: %s" % bare(conv_why), "unknown", "unknown"
    else:
        operator, supported, olm = "none", "n/a", "n/a"
    not_in_use = R["pods"].ok and not pods and s_owner is None and cr is None and unread is None

    real = [o for o in objs_for_git if o]
    own_only = len(real) == 1                     # only the claim itself was readable
    g = gitops_of(*real)
    if g["manager"] == "argocd":
        gitops = "argocd:%s%s" % ((g.get("app_namespace") + "/") if g.get("app_namespace") else "", g["app"])
    elif g["manager"] in ("flux-kustomization", "flux-helmrelease"):
        gitops = "%s:%s%s" % (g["manager"], (g.get("app_namespace") + "/") if g.get("app_namespace") else "", g["app"])
    elif own_only and unread is not None:
        gitops = "unknown: %s" % unread
    else:
        gitops = "none"
    helm = helm_of(real)
    if helm is None:
        helm = ("unknown: %s" % unread) if (own_only and unread is not None) else "none"

    wkind = (wl or "").split("/")[0]
    if not_in_use:
        route = "not in use now: no pod mounts it"
    elif cr is not None and supported == "yes" and cr["kind"] == VM_KIND and not pods and not vm_running:
        route = "tp auto (operator VirtualMachine, not running)"
    elif cr is not None and supported == "yes":
        route = "tp auto (operator %s)" % cr["kind"]
    elif cr is not None and supported == "no":
        route = "no route: operator %s is not supported" % cr["kind"]
    elif cr is not None:
        route = "unknown: %s" % ("the owner above %s could not be read" % cr["kind"])
    elif unread is not None or conv_why:
        route = "unknown: %s" % (unread or bare(conv_why))
    elif wkind == "StatefulSet":
        route = "tp auto (PV-swap, StatefulSet)"
    elif wkind in ("Deployment", "DaemonSet"):
        route = "tp auto (scale to zero, %s)" % wkind
    elif wl == "bare pod":
        route = "tp auto (bare pod: delete and copy)"
    else:
        route = "unknown: no route is known for %s" % (wl or "this holder")
    return collections.OrderedDict([
        ("operator", operator), ("managed_by", manager or "-"),
        ("operator_supported", supported), ("olm_csv", olm),
        ("gitops", gitops), ("helm_release", helm), ("platform", "yes" if is_platform(ns) else "no"),
        ("route", route), ("destination_name_note", dest_name_note(name)),
    ])


# engines
ENGINES = []
for line in DATA_ENGINES.strip().splitlines():
    parts = line.split(";")
    if len(parts) >= 5:
        ENGINES.append({"name": parts[0], "image": parts[1], "kinds": [k for k in parts[2].split(",") if k],
                        "memory_first": parts[3] == "memory-first"})
WRITE_HEAVY = re.compile(r"prometheus|thanos|loki|tempo|mimir|victoria|influx|timescale|clickhouse|"
                         r"kafka|pulsar|rabbitmq|minio|seaweed|ceph|cassandra|scylla|elasticsearch|opensearch|"
                         r"mongo|postgres|mysql|mariadb|redis|valkey|etcd|cockroach|couchbase|zookeeper|solr|milvus|tidb|virt-launcher|kubevirt", re.I)


def engine_of(images, kinds):
    for img in images:
        if re.search(NOT_ENGINE, img, re.I):
            continue
        for e in ENGINES:
            if re.search(e["image"], img, re.I):
                return e["name"], "image %s" % img.split("/")[-1][:60]
    for e in ENGINES:
        if any(k in e["kinds"] for k in kinds):
            return e["name"], "custom resource kind %s" % next(k for k in kinds if k in e["kinds"])
    return None, None


def pod_images(p):
    spec = p.get("spec") or {}
    return [c.get("image") or "" for c in (spec.get("containers") or []) + (spec.get("initContainers") or [])]


pod_claims = {}   # (ns, pvc) -> [pod]
pod_info = {}
for p in L("pods"):
    ns, name = key(p)
    phase = (p.get("status") or {}).get("phase")
    ch, last = chain_of(p)
    pod_info[(ns, name)] = {"chain": ch, "last": last, "gap": GAPS.get(id(p))}
    if phase in ("Succeeded", "Failed"):
        continue
    for v in (p.get("spec") or {}).get("volumes") or []:
        c = (v.get("persistentVolumeClaim") or {}).get("claimName")
        if c:
            pod_claims.setdefault((ns, c), []).append(p)

# StatefulSets: template names -> unmounted claims still belong to them
sts_by_ns = collections.defaultdict(list)
for s in L("sts"):
    sts_by_ns[meta(s).get("namespace")].append(s)


def sts_for_claim(ns, claim):
    for s in sts_by_ns.get(ns, []):
        for t in (s.get("spec") or {}).get("volumeClaimTemplates") or []:
            if re.match(r"^%s-%s-[0-9]+$" % (re.escape(meta(t).get("name", "\0")), re.escape(meta(s).get("name", "\0"))), claim):
                return s
    return None


# ── 3. node statistics: used bytes, inodes, node disk ───────────────────────
def node_stats(node):
    args = ["get", "--raw", "/api/v1/nodes/%s/proxy/stats/summary" % node]
    rc, out, err = kc(args, 90)
    if rc != 0:
        return node, None, explain(err, "get nodes/proxy", 90)
    try:
        return node, json.loads(out), None
    except ValueError:
        return node, None, "unknown: unparseable output (get nodes/proxy)"


node_names = [meta(n).get("name") for n in L("nodes")]
# Only the nodes that mount claims are asked, those with most first, up to a cap.
STATS_CAP = 0 if os.environ.get("TP_ALL_NODES") == "true" else int(os.environ.get("TP_STATS_CAP", "100") or 100)
_mounts = collections.Counter()
for p in L("pods"):
    where = (p.get("spec") or {}).get("nodeName")
    if where and (p.get("status") or {}).get("phase") not in ("Succeeded", "Failed") \
            and any(v.get("persistentVolumeClaim") for v in (p.get("spec") or {}).get("volumes") or []):
        _mounts[where] += 1
if R["pods"].ok:
    MOUNTING = sorted((n for n in node_names if _mounts[n]), key=lambda n: (-_mounts[n], n))
else:
    MOUNTING = list(node_names)
ASKED = MOUNTING[:STATS_CAP] if STATS_CAP else MOUNTING
NOT_ASKED = set(MOUNTING) - set(ASKED)
STATS, STATS_ERR = {}, {}
used_by_claim = {}
progress("%s get --raw /api/v1/nodes/<node>/proxy/stats/summary  (%s)" % (K, "%d of %d nodes" % (len(ASKED), len(node_names))
                                                                  if R["nodes"].status != "unknown" else "nodes not read"))
if ASKED:
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        for node, data, err in pool.map(node_stats, ASKED):
            if data is None:
                STATS_ERR[node] = err
                continue
            STATS[node] = data
            for pod in data.get("pods") or []:
                for vol in pod.get("volume") or []:
                    ref = vol.get("pvcRef")
                    if ref:
                        used_by_claim[(ref.get("namespace"), ref.get("name"))] = {
                            "used": vol.get("usedBytes"), "capacity": vol.get("capacityBytes"),
                            "inodes_used": vol.get("inodesUsed"), "inodes": vol.get("inodes"), "node": node}
STATS_CAPPED = ("; %d of %d nodes that mount claims were asked, --all-nodes asks all" % (len(ASKED), len(MOUNTING))
                if NOT_ASKED else "")
if not node_names:
    stats_reason = R["nodes"].reason if not R["nodes"].ok else "unknown: no nodes listed"
    sec("node_stats", "%s get --raw /api/v1/nodes/<node>/proxy/stats/summary" % K, "unknown", stats_reason)
elif len(STATS) == len(ASKED):
    sec("node_stats", "%s get --raw /api/v1/nodes/<node>/proxy/stats/summary" % K, "ok", STATS_CAPPED.lstrip("; "))
elif STATS:
    sec("node_stats", "%s get --raw /api/v1/nodes/<node>/proxy/stats/summary" % K, "ok",
        "partial: %d of %d nodes answered; first error: %s%s" % (len(STATS), len(ASKED), next(iter(STATS_ERR.values())), STATS_CAPPED))
else:
    sec("node_stats", "%s get --raw /api/v1/nodes/<node>/proxy/stats/summary" % K, "unknown",
        next(iter(STATS_ERR.values()), "unknown: no node answered"))
STATS_WHY = SECTIONS["node_stats"].get("reason") if SECTIONS["node_stats"]["status"] == "unknown" else None

# ── 4. persistent volumes, storage classes, SMB ─────────────────────────────
PV = {meta(p).get("name"): p for p in L("pv")}
SC = {meta(s).get("name"): s for s in L("sc")}


def pv_driver(pv):
    spec = (pv or {}).get("spec") or {}
    if spec.get("csi"):
        return spec["csi"].get("driver")
    for k in ("nfs", "hostPath", "local", "iscsi", "fc", "rbd", "cephfs", "azureFile", "flexVolume", "cifs"):
        if k in spec:
            return (spec[k].get("driver") if k == "flexVolume" else k) or k
    return None


def smb_kind(driver, pv=None, sc=None):
    d = (driver or "")
    if d == "smb.csi.k8s.io":
        return "smb.csi.k8s.io"
    if re.search(r"smb|cifs", d, re.I):
        return "driver name mentions smb/cifs: %s" % d
    if d in ("azureFile", "file.csi.azure.com"):
        proto = ((sc or {}).get("parameters") or {}).get("protocol", "")
        if proto == "nfs":
            return None
        return "azure file (SMB unless the class says protocol: nfs)"
    attrs = (((pv or {}).get("spec") or {}).get("csi") or {}).get("volumeAttributes") or {}
    if re.match(r"^(//|smb://|cifs://)", str(attrs.get("source", ""))):
        return "volume source is //host/share"
    return None


MANAGER_IGNORE = ("kube-controller-manager", "kubelet", "kubectl", "kube-scheduler", "oc")


def managers_of(o):
    out = []
    for f in meta(o).get("managedFields") or []:
        if f.get("manager") and f["manager"] not in out:
            out.append(f["manager"])
    return out


def template_spec(o):
    spec = o.get("spec") or {}
    if o.get("kind") == "CronJob":
        spec = (spec.get("jobTemplate") or {}).get("spec") or {}
    return ((spec.get("template") or {}).get("spec")) or {}


def controller_of(kind, group, objs):
    """The Deployment that reconciles an operator's custom resource, with how it
    was found. An operator the product does not know is still named."""
    deploys = L("deploy")

    def row(d, how, certainty):
        imgs = [c.get("image") or "" for c in template_spec(d).get("containers") or []]
        return collections.OrderedDict([("namespace", meta(d).get("namespace")), ("deployment", meta(d).get("name")),
                                        ("image", safe_url(imgs[0]) if imgs else None),
                                        ("evidence", how), ("certainty", certainty)])

    csv = next((x for x in csvs if csv_owns(x, kind, group)), None)
    if csv:
        for d in deploys:
            ref = owner_of(d)
            if ref and ref.get("kind") == "ClusterServiceVersion" and ref.get("name") == csv["name"]:
                return row(d, "owned by ClusterServiceVersion %s" % csv["name"], "confirmed")
    words = [m.lower() for o in objs if o for m in managers_of(o) if m not in MANAGER_IGNORE]
    for d in deploys:
        dname = (meta(d).get("name") or "").lower()
        for w in words:
            if w == dname or (len(w) > 5 and (w in dname or dname in w)):
                return row(d, "field manager %s on the objects it writes" % w, "inferred")
    stems = [group.split(".")[0].lower(), kind.lower()]
    for d in deploys:
        hay = " ".join([meta(d).get("name") or ""] + list(labels(d).values()) +
                       [c.get("image", "").split("/")[-1] for c in template_spec(d).get("containers") or []]).lower()
        if re.search(r"operator|controller|manager", hay) and any(len(x) > 3 and x in hay for x in stems):
            return row(d, "name, label or image of the Deployment matches %s" % group, "inferred")
    why = R["deploy"].reason if not R["deploy"].ok else "unknown: no Deployment or field manager points at it"
    return collections.OrderedDict([("namespace", None), ("deployment", why), ("image", None),
                                    ("evidence", "none"), ("certainty", "unknown")])


def deployment_version(ctl):
    """The version an operator's Deployment states: its version or chart label,
    or the image tag."""
    d = OBJ.get(("Deployment", ctl.get("namespace"), ctl.get("deployment")))
    if d is None:
        return None
    for k in ("app.kubernetes.io/version", "helm.sh/chart"):
        if labels(d).get(k):
            return "%s (controller label %s)" % (labels(d)[k], k)
    img = ctl.get("image") or ""
    if ":" in img.rsplit("/", 1)[-1] and "@" not in img:
        return "%s (controller image tag)" % img.rsplit(":", 1)[-1]
    return None


# ── 5. operators ─────────────────────────────────────────────────────────────
# (SUPPORTED and SUP_KINDS are built above, in section 2: the owner chain stops
# at the first kind of the catalogue.)

crds = []
if R["crd"].ok:
    for line in R["crd"].text.splitlines():
        f = line.split("\t")
        if len(f) >= 3 and f[0]:
            crds.append({"name": f[0], "group": f[1], "kind": f[2],
                         "versions": f[3].split() if len(f) > 3 else [],
                         "version_label": f[4] if len(f) > 4 and f[4] else None,
                         "scope": f[5] if len(f) > 5 else ""})
if R["crd"].ok:
    HAVE_VM = any(c["name"] == "virtualmachines.kubevirt.io" for c in crds)
csvs = []
if R["csv"].ok:
    for line in R["csv"].text.splitlines():
        f = line.split("\t")
        if len(f) >= 4 and f[1] and (len(f) < 5 or f[4] != "Copied"):
            csvs.append({"namespace": f[0], "name": f[1], "version": f[2], "phase": f[3],
                         "owns": f[5].split() if len(f) > 5 else [],
                         "groups": {n.split(".", 1)[1] for n in (f[6].split() if len(f) > 6 else []) if "." in n}})


def csv_owns(x, kind, group):
    return kind in x["owns"] and (not group or not x["groups"] or group in x["groups"])


def supported_match(crd):
    for kind, res, grp in SUPPORTED:
        if crd["kind"] != kind:
            continue
        if grp is None or crd["group"] == grp:
            return kind
    return None


op_present = []
op_crd_names = []
if R["crd"].ok:
    wanted = []
    for c in crds:
        k = supported_match(c)
        if k:
            wanted.append((k, c))
    for k, c in wanted:
        r = kget("op_cr_" + c["name"], c["name"],
                 jsonpath='jsonpath={range .items[*]}{.metadata.namespace}{"\\t"}{.metadata.name}{"\\n"}{end}',
                 label="get %s -A (names only)" % c["name"])
        if r.status == "unknown":
            CUSTOM_REFUSED.add(k)      # what its claims say without it carries that
        crs = [ln.split("\t") for ln in r.text.splitlines() if ln.strip()] if r.ok else None
        csv_hit = [x for x in csvs if csv_owns(x, k, c["group"])]
        if csv_hit:
            ver = "%s %s (OLM %s)" % (csv_hit[0]["name"], csv_hit[0]["version"], csv_hit[0]["phase"])
        elif c["version_label"]:
            ver = c["version_label"] + " (CRD label app.kubernetes.io/version)"
        elif crs and deployment_version(controller_of(k, c["group"], [])):
            ver = deployment_version(controller_of(k, c["group"], []))
        else:
            ver = "unknown: no OLM ClusterServiceVersion and no version label on the CRD"
        op_present.append({
            "kind": k, "crd": c["name"], "group": c["group"], "versions": c["versions"],
            "operator_version": ver,
            "custom_resources": len(crs) if crs is not None else r.reason,
            "namespaces": sorted({x[0] for x in crs if x and x[0]}) if crs is not None else r.reason,
            "refuses_zero": k in REFUSES_ZERO,
        })
        op_crd_names.append(c["name"])

# ── 6a. what names each claim ────────────────────────────────────────────────
APP_OF = {}          # (kind, namespace, name) -> (application namespace, name)
APP_OBJ = {}
for a in L("apps"):
    ans, aname = key(a)
    APP_OBJ[aname] = a
    for res_ in (a.get("status") or {}).get("resources") or []:
        APP_OF[(res_.get("kind"), res_.get("namespace"), res_.get("name"))] = (ans, aname)


NAMED_BY_TEMPLATE = collections.defaultdict(list)
for rname in ("deploy", "sts", "ds", "cronjob", "job", "rs", "dc", "rc"):
    for o in L(rname):
        if rname in ("job", "rs", "rc") and owner_of(o):
            continue          # the CronJob or Deployment above it names it
        for v in template_spec(o).get("volumes") or []:
            c = (v.get("persistentVolumeClaim") or {}).get("claimName")
            if c:
                NAMED_BY_TEMPLATE[(meta(o).get("namespace"), c)].append(o)


def vmis_of(ns):
    if not HAVE_VM:
        return {}
    kind = "VirtualMachineInstance"
    custom_owner({"kind": kind, "apiVersion": VM_GROUP + "/v1", "name": ""}, ns)
    return CUSTOM_OBJ.get((kind, VM_GROUP, ns)) or {}


def volume_names(spec):
    out = set()
    for v in (spec or {}).get("volumes") or []:
        for n in ((v.get("persistentVolumeClaim") or {}).get("claimName"), (v.get("dataVolume") or {}).get("name")):
            if n:
                out.add(n)
    return out


def vm_on(vm):
    """Whether the machine has a live instance, whatever its run strategy says."""
    if vm is None:
        return False
    vmi = vmis_of(meta(vm).get("namespace")).get(meta(vm).get("name"))
    return vmi is not None and (vmi.get("status") or {}).get("phase") not in ("Succeeded", "Failed")


def vm_use(ns, name):
    """(VM whose current spec names the claim, running instance that uses it)."""
    named = next((v for n, v in sorted(vms_of(ns).items())
                  if name in volume_names(((v.get("spec") or {}).get("template") or {}).get("spec"))), None)
    used = next((v for n, v in sorted(vmis_of(ns).items()) if name in volume_names(v.get("spec"))), None)
    return named, used


def dv_vm(pvc, ns):
    """The VirtualMachine owning the DataVolume of a claim, or None."""
    for ref in meta(pvc).get("ownerReferences") or []:
        if ref.get("kind") != "DataVolume":
            continue
        dv = custom_owner(ref, ns)
        up = owner_of(dv) if dv else None
        if up and up.get("kind") == VM_KIND:
            return vms_of(ns).get(up.get("name"))
    return None


HOLDER_READS = (("pods", "pods"), ("deploy", "Deployments"), ("sts", "StatefulSets"), ("ds", "DaemonSets"),
                ("job", "Jobs"), ("cronjob", "CronJobs"), ("crd", "CustomResourceDefinitions"),
                ("dc", "DeploymentConfigs"), ("rc", "ReplicationControllers"))
CR_UNREAD = []


TYPES_UNLISTED = None


ENV_UNREAD = []


def holder_unread():
    """What could not be read among the places that could name a claim, or None."""
    bad = [label for k, label in HOLDER_READS if R[k].status == "unknown"]
    if HAVE_VM and CUSTOM_REFUSED & {VM_KIND, "VirtualMachineInstance"}:
        bad.append("VirtualMachines")
    if CR_UNREAD:
        bad.append("%d custom resource type(s)" % len(CR_UNREAD))
    if TYPES_UNLISTED:
        bad.append(TYPES_UNLISTED)
    if ENV_UNREAD:
        bad.append("environment values")
    return ("%s could not be read" % ", ".join(bad)) if bad else None


# Groups whose resources record a claim without owning the application.
# Tools that read a claim (back it up, replicate it) do not own it.
READER_GROUPS = ("volsync.backube", "velero.io", "protect.trident.netapp.io")
SOURCE_PATH = re.compile(r"(^|\.)(source|sources|dataSource|dataSourceRef|sourceRef)(\.|$)|[sS]ourcePVC")
NOT_AN_OWNER_GROUP = ("volsync.backube",
                      "kubevirt.io", "snapshot.kubevirt.io", "clone.kubevirt.io", "migrations.kubevirt.io",
                      "trident.netapp.io", "protect.trident.netapp.io", "snapshot.storage.k8s.io",
                      "velero.io", "metrics.k8s.io", "groupsnapshot.storage.k8s.io")
CLAIM_KEY = re.compile(r"claim|pvc", re.I)

# A resource that names a claim can start a workload on it, or only records or
# copies it. A group this list does not know can start one.
# Trident's records keep the name a volume was provisioned with, not the claim's
# name today: they can point at another claim, so they are not searched.
# Nor are OLM's own objects: a catalogue of what can be installed, in prose.
NAMES_NOTHING = ("trident.netapp.io", "operators.coreos.com", "packages.operators.coreos.com")
STORAGE_GROUPS = ("snapshot.storage.k8s.io", "groupsnapshot.storage.k8s.io", "longhorn.io",
                  "ceph.rook.io", "cdi.kubevirt.io")
BUILT_IN_GROUPS = ("", "apps", "batch", "apps.openshift.io", "autoscaling", "policy", "rbac.authorization.k8s.io",
                   "authorization.openshift.io", "networking.k8s.io", "discovery.k8s.io", "events.k8s.io",
                   "coordination.k8s.io", "storage.k8s.io", "scheduling.k8s.io", "authorization.k8s.io",
                   "certificates.k8s.io", "node.k8s.io", "admissionregistration.k8s.io", "apiregistration.k8s.io",
                   "apiextensions.k8s.io", "flowcontrol.apiserver.k8s.io")
STARTERS = ("pod", "deployment", "statefulset", "daemonset", "replicaset", "replicationcontroller", "job", "cronjob",
            "deploymentconfig", "virtualmachine", "virtualmachineinstance")


def record_kind(kind, group):
    """None when it can start a workload, else what kind of record it is."""
    kind, group = kind.lower().rstrip("s"), group or ""
    if kind in STARTERS and group in BUILT_IN_GROUPS + ("kubevirt.io",):
        return None
    if "csi" in group.split(".") or any(group == g or group.endswith("." + g) for g in STORAGE_GROUPS):
        return "storage record"
    if group in BUILT_IN_GROUPS or group in READER_GROUPS or group in NOT_AN_OWNER_GROUP:
        return "record"
    return None


def cluster_claim_refs(node, path, loose, hits):
    """A cluster-scoped object names a claim only together with its namespace:
    under each mapping that carries one, the claim fields of that namespace."""
    if isinstance(node, dict):
        ns = next((node[k] for k in ("namespace", "claimNamespace", "pvcNamespace")
                   if isinstance(node.get(k), str)), None)
        if ns in loose:
            found = []
            claim_refs(node, path, loose[ns], found)
            hits.extend((ns, claim, field) for claim, field in found)
            return
        for k, v in node.items():
            cluster_claim_refs(v, path + [str(k)], loose, hits)
    elif isinstance(node, list):
        for v in node:
            cluster_claim_refs(v, path, loose, hits)


# A custom resource can name a claim in any field and in any shape: a plain
# name, `ns/name`, `pvc://name/path`, an argument, a manifest inside a text.
# Who owns a claim is still decided by the claim fields below. This only stops a
# claim from being given no owner.
# A name counts as the whole value of a field, or as a delimited part of a text
# with no spaces. A word inside any other text, or a part of a path, is only
# reported as found there: no format of a text is guessed. `pvc://name/...` and
# `namespace/name` are not paths.
NAME_PART = re.compile(r"[^A-Za-z0-9._-]+")
CHUNK_END = re.compile(r"[^A-Za-z0-9._:/-]+")
PVC_URI = re.compile(r"pvc://([A-Za-z0-9._-]+)(?:/|$)")
NAMESPACE_NAMES = set(key(o)[1] for o in L("namespaces")) | set(key(o)[0] for o in L("pvc"))


def names_of_value(text):
    """(names a text with no spaces says, names that are only parts of a path)."""
    said, path = [], []
    for chunk in CHUNK_END.split(text):
        if "/" not in chunk:
            said += NAME_PART.split(chunk)
            continue
        uri, pair = PVC_URI.match(chunk), chunk.split("/")
        if uri:
            said.append(uri.group(1))
            path += NAME_PART.split(chunk[uri.end():])
        elif len(pair) == 2 and pair[0] in NAMESPACE_NAMES:
            said += pair
        else:
            path += NAME_PART.split(chunk)
    return said, path
# Written for a person, or a copy of another object: not searched.
PROSE_KEYS = ("description", "displayname", "message", "reason", "icon", "documentation")
COPIED_KEYS = ("last-applied", "alm-examples")


def names_said(node, out, words, path=""):
    """{name: where it is written first}: `out` for what a value says by itself,
    `words` for what only appears inside a text with spaces or lines."""
    if isinstance(node, dict):
        for k, v in node.items():
            key_ = str(k)
            if key_ == "managedFields" or key_.lower() in PROSE_KEYS or any(c in key_ for c in COPIED_KEYS):
                continue
            names_said(v, out, words, "%s.%s" % (path, key_) if path else key_)
    elif isinstance(node, list):
        for i, v in enumerate(node):
            names_said(v, out, words, "%s[%d]" % (path, i))
    elif isinstance(node, str):
        text = node.strip()
        said, rest = ([], NAME_PART.split(text)) if re.search(r"\s", text) else names_of_value(text)
        for found, names in ((out, said), (words, rest)):
            for name_ in names:
                if name_.strip("."):
                    found.setdefault(name_.strip("."), path)


def names_of_object(o, kind):
    """(values, words, status) of an object, without what only says which object
    it is. A DataVolume is the exception: its own name, and the claim its status
    names, are its claim. `status` is what only the status writes."""
    own = ("namespace", "uid", "selfLink", "resourceVersion", "generateName")
    if kind != "DataVolume":
        own += ("name",)
    body = dict((k, v) for k, v in o.items() if k not in ("apiVersion", "kind"))
    if isinstance(body.get("metadata"), dict):
        body["metadata"] = dict((k, v) for k, v in body["metadata"].items() if k not in own)
    status = body.pop("status", None)
    out, words, then = {}, {}, {}
    names_said(body, out, words)
    names_said(status, then, then, "status")
    if kind == "DataVolume" and isinstance(status, dict) and status.get("claimName") in then:
        out.setdefault(status["claimName"], "status.claimName")
    only = dict((n, at) for n, at in then.items() if n not in out and n not in words)
    return out, words, only


def claim_refs(node, path, wanted, hits):
    if isinstance(node, dict):
        for k, v in node.items():
            claim_refs(v, path + [str(k)], wanted, hits)
    elif isinstance(node, list):
        for v in node:
            claim_refs(v, path, wanted, hits)
    elif isinstance(node, str) and node in wanted:
        joined = ".".join(path)
        if (CLAIM_KEY.search(joined) or joined.endswith("dataVolume.name")) and not SOURCE_PATH.search(joined):
            hits.append((node, joined))


# Custom resources are read only when some claim has no holder yet, once per
# CRD, and only the field path that names a claim is kept.
CR_NAMES = collections.defaultdict(list)   # (ns, claim) -> [(kind, group, name, field)]
_loose = collections.defaultdict(set)
for pvc in L("pvc"):
    ns, name = key(pvc)
    if (ns, name) in pod_claims or sts_for_claim(ns, name) is not None or (ns, name) in NAMED_BY_TEMPLATE \
            or owner_of(pvc) or any(vm_use(ns, name)):
        continue
    _loose[ns].add(name)
# Every namespaced type of the cluster is read, whatever its domain or whoever
# makes it: who names a claim cannot be told from the name of a type. The only
# types left out are these, by name.
NEVER_READ = collections.OrderedDict([("secrets", "their contents are never read"),
                                      ("configmaps", "their contents are never read")])
# Read in their own section, with more care than a search for a name.
READ_ELSEWHERE = {"pods", "persistentvolumeclaims", "persistentvolumes", "events", "events.events.k8s.io",
                  "deployments.apps", "statefulsets.apps", "daemonsets.apps", "replicasets.apps", "jobs.batch",
                  "cronjobs.batch", "replicationcontrollers", "deploymentconfigs.apps.openshift.io"}
READ_BY = collections.defaultdict(set)      # (ns, claim) -> {"Kind/name"} that name it, owner or not
NAMER_GROUP = collections.defaultdict(set)  # "Kind/name" -> the API groups it was read in
NAMED_AT = {}                               # (ns, claim, "Kind/name") -> the field that says it
TEXT_AT = collections.defaultdict(set)      # (ns, claim) -> "Kind/name (group) in field" of a text holding the word
SEARCHED = collections.OrderedDict([("namespaced custom resource types", 0), ("cluster-scoped custom resource types", 0),
                                    ("other API resource types", 0)])
TYPES_UNLISTED = None
# The claims that could be left with no owner: those with no known holder, and the
# disks of a DataVolume, whose own DataVolume is not somebody else naming them.
_doubt = collections.defaultdict(set)       # ns -> {claim}
def note_names(ns, name, kind_, group_, where, words, labelled=(), past=None):
    """What one resource names: by a value (READ_BY), or only inside a text (TEXT_AT)."""
    namer = "%s/%s" % (kind_, name)
    said = set(where)
    if record_kind(kind_, group_) is None:           # a record uses nothing, whatever its text says
        for claim_ns in (said | set(words) | {ns}) & set(_doubt):
            meant = (said | set(words)) & _doubt[claim_ns]
            if claim_ns == ns:
                meant -= set(labelled)
            for claim in meant:
                by_value = claim in said and (claim_ns == ns or claim_ns in said)
                if not by_value and OWN_REFERENCE.get((claim_ns, claim)) != namer:
                    TEXT_AT[(claim_ns, claim)].add((0, "%s%s in %s" % (
                        namer, "" if group_ in CORE_GROUPS else " (%s)" % group_, words.get(claim) or where.get(claim))))
        past = past or {}
        for claim_ns in (said | set(words) | set(past) | {ns}) & set(_doubt):
            for claim in set(past) & _doubt[claim_ns]:
                if OWN_REFERENCE.get((claim_ns, claim)) != namer:
                    TEXT_AT[(claim_ns, claim)].add((1, "%s%s in %s" % (
                        namer, "" if group_ in CORE_GROUPS else " (%s)" % group_, past[claim])))
    # A resource names a claim of its own namespace, or of one it names.
    for claim_ns in (said | {ns}) & set(_doubt):
        meant = said & _doubt[claim_ns]
        if claim_ns == ns:
            meant = meant | set(labelled)
        for claim in meant:
            if OWN_REFERENCE.get((claim_ns, claim)) != namer:
                READ_BY[(claim_ns, claim)].add(namer)
                NAMER_GROUP[namer].add(group_)
                NAMED_AT[(claim_ns, claim, namer)] = where.get(claim, "metadata.name, the value of a label of the claim")


OWN_REFERENCE, LABELLED = {}, collections.defaultdict(set)
for pvc in L("pvc"):
    ns, name = key(pvc)
    owner_ = owner_of(pvc) or {}
    if name in _loose.get(ns, ()) or owner_.get("kind") == "DataVolume":
        _doubt[ns].add(name)
        if owner_:
            OWN_REFERENCE[(ns, name)] = "%s/%s" % (owner_.get("kind"), owner_.get("name"))
        for value in (meta(pvc).get("labels") or {}).values():
            LABELLED[(ns, str(value))].add(name)        # (namespace, label value) -> claims
if (_loose or _doubt) and R["crd"].ok:
    to_read = [(c["name"], c["kind"], c["group"], c.get("scope") == "Cluster", True) for c in crds]
    rc, out, err = kc(["api-resources", "--namespaced=true", "--verbs=list", "-o", "name"], READ_TIMEOUT)
    if rc != 0:
        TYPES_UNLISTED = "the list of resource types (%s)" % explain(err, "api-resources", READ_TIMEOUT)
    else:
        known_ = set(c["name"] for c in crds)
        for name_ in out.split():
            if name_ not in known_ and name_ not in READ_ELSEWHERE and name_ not in NEVER_READ:
                plural_, _dot, group_ = name_.partition(".")
                to_read.append((name_, plural_, group_, False, False))
    for type_name, kind_, group_, cluster_wide, custom in to_read:
        if type_name in NEVER_READ or type_name in READ_ELSEWHERE or group_ in NAMES_NOTHING:
            continue
        res = kget("cr_" + type_name, type_name, label="get %s -A (which of them names a claim)" % type_name)
        if res.status == "unknown":
            CR_UNREAD.append(type_name)
            continue
        SEARCHED["other API resource types" if not custom else "cluster-scoped custom resource types"
                 if cluster_wide else "namespaced custom resource types"] += 1
        for o in res.items:
            ns, name = key(o)
            where, words, past = names_of_object(o, kind_)
            note_names(ns, name, kind_, group_, where, words, LABELLED.get((ns, name), set()), past)
            if cluster_wide:
                found = []
                cluster_claim_refs(o.get("spec") or {}, ["spec"], _loose, found)
                hits_ = [(claim_ns, claim, field) for claim_ns, claim, field in found]
            elif ns in _loose:
                hits = []
                claim_refs(o.get("spec") or {}, ["spec"], _loose[ns], hits)
                claim_refs(o.get("template") or {}, ["template"], _loose[ns], hits)
                # A status records what happened (a volume migration keeps the old
                # source claim there), never what is used. The exception is the
                # field that names the CURRENT claim of its kind.
                if (kind_, group_) == ("DataVolume", "cdi.kubevirt.io"):
                    current = (o.get("status") or {}).get("claimName")
                    if current in _loose[ns]:
                        hits.append((current, "status.claimName"))
                hits_ = [(ns, claim, field) for claim, field in hits]
            else:
                continue
            for claim_ns, claim, field in hits_:
                if group_ in NOT_AN_OWNER_GROUP:
                    READ_BY[(claim_ns, claim)].add("%s/%s" % (kind_, name))
                    NAMER_GROUP["%s/%s" % (kind_, name)].add(group_)
                else:
                    CR_NAMES[(claim_ns, claim)].append((kind_, group_, name, field, owner_of(o)))

# A workload that was read names a claim too: in its command, its arguments,
# its environment or the annotations of its template. No further read.


def said_by_template(meta_, spec_, at):
    """(values, words) of one pod template or pod: {name: field}."""
    out, words = {}, {}
    names_said(meta_.get("annotations") or {}, out, words, at + "metadata.annotations")
    for field in ("containers", "initContainers"):
        for i, c in enumerate((spec_ or {}).get(field) or []):
            where = "%sspec.%s[%d]." % (at, field, i)
            for part in ("command", "args"):
                names_said(c.get(part) or [], out, words, where + part)
            for j, e in enumerate(c.get("env") or []):
                if isinstance(e, dict) and isinstance(e.get("value"), str):
                    names_said(e["value"], out, words, "%senv[%d].value" % (where, j))
            for hit in c.get("envNames") or []:
                (out if hit["whole"] else words).setdefault(hit["name"], "%senv[%d].value" % (where, hit["at"]))
            if c.get("envSkipped") and not ENV_UNREAD:
                ENV_UNREAD.append(True)
    return out, words


def note_workloads():
    for kind_, group_, rname in (("Deployment", "apps", "deploy"), ("StatefulSet", "apps", "sts"),
                                 ("DaemonSet", "apps", "ds"), ("ReplicaSet", "apps", "rs"), ("Job", "batch", "job"),
                                 ("CronJob", "batch", "cronjob"), ("ReplicationController", "", "rc"),
                                 ("DeploymentConfig", "apps.openshift.io", "dc"), ("Pod", "", "pods")):
        for o in L(rname):
            ns, name = key(o)
            # Said once: what a counted workload owns is that workload's template.
            owner_ = owner_of(o)
            if owner_ and (owner_.get("kind"), ns, owner_.get("name")) in OBJ:
                continue
            spec_ = o.get("spec") or {}
            if kind_ == "Pod":
                if (o.get("status") or {}).get("phase") in ("Succeeded", "Failed"):
                    continue
                where, words = said_by_template(meta(o), spec_, "")
            else:
                at = "spec.template."
                if kind_ == "CronJob":
                    spec_, at = (spec_.get("jobTemplate") or {}).get("spec") or {}, "spec.jobTemplate.spec.template."
                tmpl = spec_.get("template") or {}
                where, words = said_by_template(meta(tmpl), tmpl.get("spec"), at)
                # Its own annotations were read as well.
                names_said(meta(o).get("annotations") or {}, where, words, "metadata.annotations")
            note_names(ns, name, kind_, group_, where, words)


note_workloads()

# ── 6. PVC rows ─────────────────────────────────────────────────────────────
NO_SC_STATIC = "static PV (no StorageClass)"
ARGO_PRESENT = R["apps"].ok and bool(R["apps"].items)
unsupported_owners = collections.OrderedDict()   # "Kind.group" -> {pvcs, namespaces}
rows = []
nsf = set(NS_FILTER)

for pvc in L("pvc"):
    ns, name = key(pvc)
    if nsf and ns not in nsf:
        continue
    spec, st = pvc.get("spec") or {}, pvc.get("status") or {}
    volname = spec.get("volumeName") or ""
    pv = PV.get(volname)
    scn = spec.get("storageClassName") or ((pv or {}).get("spec") or {}).get("storageClassName") or ""
    sc = SC.get(scn)
    req = qty(((spec.get("resources") or {}).get("requests") or {}).get("storage"))
    cap = qty((st.get("capacity") or {}).get("storage"))
    # An application's pod first: a mover of a backup tool only reads the claim.
    pods = sorted(pod_claims.get((ns, name), []), key=lambda x: bool(
        labels(x).get("app") == "pvc-migration" or labels(x).get("app.kubernetes.io/created-by") == "volsync"))
    mounted_by, chains, images, kinds, owner_cr, wl = [], [], [], [], None, None
    objs_for_git = [pvc]
    gaps = []
    for p in pods:
        pi = pod_info.get(key(p)) or {"chain": [], "last": p}
        ch = pi["chain"]
        if pi.get("gap"):
            gaps.append(pi["gap"])
        mounted_by.append({"pod": meta(p).get("name"), "phase": (p.get("status") or {}).get("phase"),
                           "controller": ("%s/%s" % (ch[-1]["kind"], ch[-1]["name"])) if ch else "bare pod"})
        images += pod_images(p)
        for c in ch:
            if c["kind"] in WORKLOAD_KINDS and wl is None:
                wl = "%s/%s" % (c["kind"], c["name"])
            if c["group"] not in CORE_GROUPS and c["group"] not in ("volsync.backube",) and (owner_cr is None or (
                    not kind_is_supported(owner_cr["kind"], owner_cr["group"]) and kind_is_supported(c["kind"], c["group"]))):
                owner_cr = {"kind": c["kind"], "group": c["group"], "name": c["name"]}
            kinds.append(c["kind"])
        objs_for_git += [pi["last"], p]
    s_owner = None
    if not pods:
        s_owner = sts_for_claim(ns, name)
        if s_owner is not None:
            wl = "StatefulSet/%s (claim of its volumeClaimTemplates; %s)" % (
                meta(s_owner).get("name"), "unknown whether a pod mounts it" if R["pods"].status == "unknown"
                else "no pod mounts it now")
            ch2, last2 = chain_of(s_owner)
            if GAPS.get(id(s_owner)):
                gaps.append(GAPS[id(s_owner)])
            for c in ch2:
                if c["group"] not in CORE_GROUPS and (owner_cr is None or (
                        owner_cr["kind"] not in SUP_KINDS and c["kind"] in SUP_KINDS)):
                    owner_cr = {"kind": c["kind"], "group": c["group"], "name": c["name"]}
                kinds.append(c["kind"])
            objs_for_git += [s_owner, last2]
    if wl is None and mounted_by:
        wl = mounted_by[0]["controller"]
    t_owner, vm_note = None, None
    vm_named, vm_used = vm_use(ns, name)
    vm = vm_named
    if vm_used is not None and vm is None:
        vm = vms_of(ns).get(meta(vm_used).get("name"))
        if vm is not None:
            vm_note = "the running instance uses it, the VirtualMachine spec no longer names it"
    elif vm_used is None and vm_on(vm_named):
        vm_note = "the VirtualMachine spec names it, the running instance does not use it"
    vm_running = vm_on(vm)
    if vm is not None:
        objs_for_git.append(vm)
        if owner_cr is None or owner_cr["kind"] not in SUP_KINDS:
            owner_cr = {"kind": VM_KIND, "group": VM_GROUP, "name": meta(vm).get("name")}
            kinds.append(VM_KIND)
        if not pods:
            wl = "VirtualMachine/%s (%s)" % (meta(vm).get("name"), "running" if vm_running else "not running")
    elif not pods and s_owner is None and R["pods"].ok:
        # With the pod list unread a template settles nothing: whatever mounts
        # the claim now may be something else.
        named = NAMED_BY_TEMPLATE.get((ns, name))
        if named:
            t_owner = named[0]
            wl = "%s/%s" % (t_owner.get("kind"), meta(t_owner).get("name"))
            ch2, last2 = chain_of(t_owner)
            if GAPS.get(id(t_owner)):
                gaps.append(GAPS[id(t_owner)])
            for c in ch2:
                if c["group"] not in CORE_GROUPS and (owner_cr is None or c["kind"] in SUP_KINDS):
                    owner_cr = {"kind": c["kind"], "group": c["group"], "name": c["name"]}
                kinds.append(c["kind"])
            objs_for_git += [t_owner, last2]
    old_vm = dv_vm(pvc, ns) if vm is None else None
    for ref in meta(pvc).get("ownerReferences") or []:
        if ref.get("kind") == "DataVolume":
            dv = custom_owner(ref, ns)
            if dv:
                objs_for_git.insert(1, dv)
    # The product's own is excluded by the same kind AND group the operator section uses
    # (TP_OUR_OWN_KIND / TP_OUR_OWN_GROUP, defined once at the top of the script).
    if owner_cr and owner_cr["kind"] not in SUP_KINDS and owner_cr["kind"] != "VirtualMachineInstance" \
            and (owner_cr["kind"], owner_cr["group"]) != OUR_OWN:
        un = unsupported_owners.setdefault("%s.%s" % (owner_cr["kind"], owner_cr["group"]), {"claims": 0, "namespaces": set()})
        un["claims"] += 1
        un["namespaces"].add(ns)
    named_cr = CR_NAMES.get((ns, name))
    if named_cr and owner_cr is None and not pods and s_owner is None and t_owner is None:
        kind_, grp_, cname_, _field, _up = named_cr[0]
        owner_cr = {"kind": kind_, "group": grp_, "name": cname_}
        wl = "%s/%s" % (kind_, cname_)
    # Nothing mounts it and nothing names it: the operator's own labels on the
    # claim still say whose it is (a stopped or hibernated database).
    if owner_cr is None and not pods and s_owner is None and t_owner is None and not meta(pvc).get("ownerReferences"):
        found, why = conv_operator(ns, [pvc], OWN_CONV + CLAIM_CONV)
        if found:
            owner_cr = {"kind": found["kind"], "group": found["group"], "name": found["name"]}
            wl = "%s/%s" % (found["kind"], found["name"])
        elif why:
            gaps.append(why.replace("unknown: ", ""))
    ocr = pvc.get("metadata", {}).get("ownerReferences") or []
    for ref in ocr:
        if group_of(ref.get("apiVersion")) not in CORE_GROUPS and owner_cr is None:
            owner_cr = {"kind": ref.get("kind"), "group": group_of(ref.get("apiVersion")), "name": ref.get("name"),
                        "via": "claim ownerReference"}
    engine, engine_why = engine_of(images, kinds + ([owner_cr["kind"]] if owner_cr else []))

    # used bytes and files
    stat = used_by_claim.get((ns, name))
    if stat and isinstance(stat.get("used"), (int, float)):
        used, used_src = stat["used"], "kubelet stats/summary (node %s)" % stat["node"]
    elif STATS_WHY:
        used, used_src = STATS_WHY, None
    elif pods and all((p.get("spec") or {}).get("nodeName") in NOT_ASKED for p in pods):
        used, used_src = "unknown: the node was not asked (%d of %d nodes with mounted claims, --all-nodes asks all)" % (
            len(ASKED), len(MOUNTING)), None
    elif not pods:
        used, used_src = "unknown: not mounted by any live pod, kubelet reports nothing for it", None
    else:
        used, used_src = "unknown: kubelet did not report this volume (node stats incomplete)", None
    if stat and isinstance(stat.get("inodes_used"), (int, float)):
        inodes, inodes_src = stat["inodes_used"], "kubelet inodesUsed: files+dirs on that filesystem; on NFS or a shared filesystem it can be the whole export"
    elif STATS_WHY:
        inodes, inodes_src = STATS_WHY, None
    else:
        inodes, inodes_src = "unknown: not mounted, no kubelet figure", None
    big_basis = req if req is not None else cap
    reasons = []
    if engine:
        reasons.append("data engine: %s (%s)" % (engine, engine_why))
    elif any(WRITE_HEAVY.search(i) for i in images if not re.search(NOT_ENGINE, i, re.I)):
        reasons.append("image of a write-heavy application (%s)" % next(i for i in images if WRITE_HEAVY.search(i)).split("/")[-1][:50])
    if owner_cr and owner_cr["kind"] in SUP_KINDS:
        reasons.append("owned by operator CR %s/%s" % (owner_cr["kind"], owner_cr["name"]))
    if spec.get("volumeMode") == "Block":
        reasons.append("raw block volume")
    if any(k in ("VirtualMachine", "VirtualMachineInstance") for k in kinds):
        reasons.append("virtual machine disk (large files rewritten in place)")
    if req is not None and req >= TIB and reasons:
        reasons.append("%s provisioned" % human(req))
    driver = pv_driver(pv) or (sc or {}).get("provisioner") or ((pvc.get("metadata") or {}).get("annotations") or {}).get("volume.beta.kubernetes.io/storage-provisioner")
    smb = smb_kind(driver, pv, sc) or smb_kind((sc or {}).get("provisioner"), pv, sc)
    owner = owner_of_claim(pvc, ns, name, pods, s_owner if s_owner is not None else t_owner,
                           owner_cr, objs_for_git, wl, gaps, vm_running)
    block = spec.get("volumeMode") == "Block"
    if block:
        used, used_src = "unknown: not measurable from the kubelet (raw block volume)", None
    row = collections.OrderedDict([
        ("namespace", ns), ("name", name), ("phase", st.get("phase")),
        ("requested_bytes", req if req is not None else "unknown: no storage request"),
        ("capacity_bytes", cap if cap is not None else "unknown: not bound"),
        ("used_bytes", used), ("used_source", used_src),
        ("used_note", "occupied after storage efficiency, the copy may move more. Informational, not used for sizing"),
        ("storage_class", scn or (NO_SC_STATIC if volname else "unknown: none")), ("provisioner", (sc or {}).get("provisioner") or driver or "unknown"),
        ("access_modes", spec.get("accessModes") or []), ("volume_mode", spec.get("volumeMode") or "Filesystem"),
        ("volume", volname or None),
        ("reclaim_policy", ((pv or {}).get("spec") or {}).get("persistentVolumeReclaimPolicy") or ("unknown: no PV" if volname else "unknown: not bound")),
        ("mounted", bool(pods)), ("mounted_by", mounted_by[:6]), ("workload", wl or ("none: nothing mounts it" if not pods else "unknown")),
        ("operator_cr", owner_cr), ("gitops", gitops_of(*[o for o in objs_for_git if o])),
        ("owner", owner),
        ("data_engine", engine),
        ("inodes_used", inodes), ("inodes_source", inodes_src),
        ("file_count", "unknown: not measured; re-run with --count-files, or read inodes_used"),
        ("combo_candidate", bool(reasons)), ("combo_reasons", reasons),
        ("smb", smb), ("images", sorted({i for i in images if i})[:6]),
    ])
    row["_pods"] = pods
    if block:
        row["inodes_used"] = row["inodes_source"] = None
        row["inodes_used"] = "unknown: not measurable from the kubelet (raw block volume)"
    row["_ex"] = {"pvc": pvc, "sts": s_owner, "cr": owner_cr, "gaps": gaps, "tmpl": t_owner,
                  "vm": vm, "vm_running": vm_running, "vm_note": vm_note, "old_vm": old_vm,
                  "conv": owner["operator"]}
    rows.append(row)


# ── 6b. every claim explained: who created it, what it is, what controls it ──
# One conclusion per claim with the data it rests on. `confirmed` is a field of
# an object that says it (ownerReference, volume of a template, a custom
# resource that names the claim). `inferred` is a name or a label. `unknown`
# is a read that failed. "not in use now" is only said when every place that could
# name the claim was read.
EV_BY_CLAIM = collections.defaultdict(list)
for e in L("events"):
    io = e.get("involvedObject") or e.get("regarding") or {}
    if io.get("kind") == "PersistentVolumeClaim":
        EV_BY_CLAIM[(io.get("namespace"), io.get("name"))].append(
            "event %s from %s" % (e.get("reason"), (e.get("source") or {}).get("component") or e.get("reportingComponent") or "unknown"))


CRD_BY_KIND = {(c["kind"], c["group"]): c for c in crds}
CONTROLLER_CACHE = {}


def operator_detail(kind, group, cr_name, ns, objs):
    crd = CRD_BY_KIND.get((kind, group))
    ck = (kind, group)
    if ck not in CONTROLLER_CACHE:
        CONTROLLER_CACHE[ck] = controller_of(kind, group, objs)
    ctl = CONTROLLER_CACHE[ck]
    csv = next((x for x in csvs if csv_owns(x, kind, group)), None)
    img = ctl.get("image") or ""
    tag = img.rsplit(":", 1)[-1] if ":" in img.rsplit("/", 1)[-1] else None
    if csv:
        version = "%s (OLM %s)" % (csv["version"], csv["name"])
    elif crd and crd["version_label"]:
        version = "%s (CRD label app.kubernetes.io/version)" % crd["version_label"]
    elif deployment_version(ctl):
        version = deployment_version(ctl)
    else:
        version = "unknown: no ClusterServiceVersion, version label or image tag"
    return collections.OrderedDict([
        ("crd", crd["name"] if crd else "unknown: CRD list not read or no such CRD"),
        ("group", group), ("kind", kind), ("cr", "%s/%s" % (ns, cr_name)),
        ("api_versions", crd["versions"] if crd else []), ("supported", kind_is_supported(kind, group)),
        ("operator_version", "%s (unknown: ClusterServiceVersions not read)" % version
         if R["csv"].status == "unknown" and not str(version).startswith("unknown") else version), ("controller", ctl)])


HOLDER_READS = (("pods", "pods"), ("deploy", "Deployments"), ("sts", "StatefulSets"), ("ds", "DaemonSets"),
                ("job", "Jobs"), ("cronjob", "CronJobs"), ("crd", "CustomResourceDefinitions"),
                ("dc", "DeploymentConfigs"), ("rc", "ReplicationControllers"))


def created_by(pvc, s_owner):
    """(who, evidence)"""
    ref = owner_of(pvc)
    if ref:
        return "%s/%s" % (ref.get("kind"), ref.get("name")), "ownerReference on the claim"
    a, lab, mgr = annos(pvc), labels(pvc), managers_of(pvc)
    if s_owner is not None:
        return ("StatefulSet controller, from a volumeClaimTemplate of %s" % meta(s_owner).get("name"),
                "claim name <template>-<statefulset>-<ordinal>")
    if a.get("meta.helm.sh/release-name"):
        return "Helm release %s" % a["meta.helm.sh/release-name"], "annotation meta.helm.sh/release-name"
    if a.get("argocd.argoproj.io/tracking-id"):
        return "Argo CD application %s" % a["argocd.argoproj.io/tracking-id"].split(":")[0], "annotation argocd.argoproj.io/tracking-id"
    if lab.get("velero.io/restore-name"):
        return "Velero restore %s" % lab["velero.io/restore-name"], "label velero.io/restore-name"
    hand = [m for m in mgr if m not in ("kube-controller-manager", "kubelet", "kube-scheduler")]
    if hand:
        how = {"kubectl": "a person or a script with kubectl", "oc": "a person or a script with oc"}
        first = hand[0]
        return (next((v for k, v in how.items() if first.startswith(k)), first),
                "managedFields manager %s" % ", ".join(hand[:3]))
    return "unknown: the claim carries no ownerReference, tool annotation or field manager", "none"


def stale_vm(r):
    """The VirtualMachine that owns a claim and neither names it nor mounts it,
    or None. With a machine list refused nobody can tell."""
    ex = r["_ex"]
    if r["_pods"] or ex["vm"] is not None or CUSTOM_REFUSED & {VM_KIND, "VirtualMachineInstance"}:
        return None
    return next((x.get("name") for x in meta(ex["pvc"]).get("ownerReferences") or [] if x.get("kind") == VM_KIND), None)


def explain_claim(r):
    ns, name = r["namespace"], r["name"]
    ex, pods = r["_ex"], r["_pods"]
    pvc, s_owner = ex["pvc"], ex["sts"]
    evidence, certainty, idle_dv = [], "confirmed", False
    chain = []          # top first: [{kind, name}]
    workload, state = None, None
    named = [ex["tmpl"]] if ex["tmpl"] is not None else []
    who, who_ev = created_by(pvc, s_owner)
    objs = [pvc]

    def up(o):
        ch, last = chain_of(o)
        objs.extend([o, last])
        return [{"kind": c["kind"], "name": c["name"], "group": c["group"]} for c in reversed(ch)]

    def me(o, kind=None):
        return {"kind": kind or o.get("kind"), "name": meta(o).get("name"), "group": group_of(o.get("apiVersion"))}

    cr_refs = CR_NAMES.get((ns, name), [])
    if pods:
        p = pods[0]
        chain = up(p) + [me(p, "Pod")]
        top = [c for c in chain[:-1] if c["kind"] in WORKLOAD_KINDS]
        workload = "%s/%s" % (top[-1]["kind"], top[-1]["name"]) if top else "Pod/%s (no controller)" % meta(p).get("name")
        phases = [(x.get("status") or {}).get("phase") for x in pods]
        state = "mounted" if "Running" in phases else "pod %s: not mounted" % str(phases[0] or "unknown").lower()
        evidence.append("volume of pod %s" % meta(p).get("name"))
        if len(chain) > 1:
            evidence.append("ownerReferences of the pod and of what owns it")
    elif s_owner is not None:
        chain = up(s_owner) + [me(s_owner, "StatefulSet")]
        workload = "StatefulSet/%s" % meta(s_owner).get("name")
        reps = (s_owner.get("spec") or {}).get("replicas", 1)
        ordinal = int(name.rsplit("-", 1)[1])
        if reps == 0:
            state = "stopped: StatefulSet scaled to zero"
        elif ordinal >= reps:
            state = "%s ordinal %d is above the %d replica(s) of the StatefulSet" % (
                "not in use now;" if R["pods"].ok else "unknown: pods not read,", ordinal, reps)
        else:
            state = "no pod now: StatefulSet replica %d is not running" % ordinal
        evidence.append("volumeClaimTemplates of StatefulSet %s" % meta(s_owner).get("name"))
    elif named:
        o = named[0]
        chain = up(o) + [me(o)]
        workload = "%s/%s" % (o["kind"], meta(o).get("name"))
        if o["kind"] == "CronJob":
            state = "scheduled: CronJob uses it at its times (%s)" % (o.get("spec") or {}).get("schedule")
        elif o["kind"] == "Job":
            state = "used by a Job, no pod now"
        elif (o.get("spec") or {}).get("replicas") == 0:
            state = "stopped: %s scaled to zero" % o["kind"]
        else:
            state = "no pod now: named by the %s template" % o["kind"]
        evidence.append("claimName in the pod template of %s %s" % (o["kind"], meta(o).get("name")))
    elif ex["vm"] is not None:
        vm = ex["vm"]
        chain = [{"kind": VM_KIND, "name": meta(vm).get("name"), "group": VM_GROUP}]
        ref = owner_of(pvc) or {}
        if ref:
            chain.append({"kind": ref.get("kind"), "name": ref.get("name"), "group": group_of(ref.get("apiVersion"))})
        workload = "VirtualMachine/%s" % meta(vm).get("name")
        state = "virtual machine disk, the machine is %s" % ("running" if ex["vm_running"] else "not running")
        evidence.append("volumes of VirtualMachine %s" % meta(vm).get("name"))
    elif (owner_of(pvc) or {}).get("kind") == "DataVolume" and not cr_refs:
        ref = owner_of(pvc)
        chain = [{"kind": "DataVolume", "name": ref.get("name"), "group": group_of(ref.get("apiVersion"))}]
        workload = "DataVolume/%s" % ref.get("name")
        if ex["old_vm"] is not None:
            idle_dv = R["pods"].ok
            state = "%s DataVolume owned by VirtualMachine %s, which no longer names it" % (
                "not in use now;" if idle_dv else "unknown: pods not read,", meta(ex["old_vm"]).get("name"))
        elif not R["pods"].ok:
            state, certainty = "unknown: pods not read", "unknown"
        else:
            state, idle_dv = ("not in use now; DataVolume/%s owns it and no VirtualMachine uses it. Do not delete on this evidence"
                              % ref.get("name")), True
            certainty = "unknown" if holder_unread() else "inferred"
        evidence.append("ownerReference of the claim: DataVolume %s" % ref.get("name"))
    elif owner_of(pvc) or (ex["cr"] is not None and not cr_refs):
        ref = owner_of(pvc) or {}
        if ref:
            chain = [{"kind": ref.get("kind"), "name": ref.get("name"), "group": group_of(ref.get("apiVersion"))}]
            evidence.append("ownerReference of the claim: %s %s" % (ref.get("kind"), ref.get("name")))
        else:
            chain = [{"kind": ex["cr"]["kind"], "name": ex["cr"]["name"], "group": ex["cr"]["group"]}]
        workload = "%s/%s" % (chain[0]["kind"], chain[0]["name"])
        state = "owned by %s, no pod now" % chain[0]["kind"]
        gone = stale_vm(r)
        if gone:
            restored = name.startswith("restore-") or any("restore.kubevirt.io" in k for k in list(labels(pvc)) + list(annos(pvc)))
            state = ("left by a restore of %s, not in use" % gone) if restored else \
                "owned by VirtualMachine %s, which does not use it, not in use" % gone
    elif cr_refs:
        kind, grp, cname, field, _ref = cr_refs[0]
        chain = [{"kind": kind, "name": cname, "group": grp}]
        workload = "%s/%s" % (kind, cname)
        state = "named by a custom resource, no pod now"
        evidence.append("field %s of %s %s" % (field, kind, cname))

    for kind, grp, cname, field, _ref in cr_refs:
        if state != "named by a custom resource, no pod now":
            evidence.append("field %s of %s %s" % (field, kind, cname))
    if R["pods"].status == "unknown" and "no pod now" in (state or ""):
        state = "unknown: pods not read, %s" % re.sub(r",? ?no pod now:? ?", " ", state).replace(
            " is not running", "").strip()

    # A label convention (operator without ownerReference), already confirmed
    # by reading the custom resource.
    conv = ex["conv"]
    if "/" in conv and not conv.startswith(("unknown", "none")):
        kind, cname = conv.split(" (")[0].split("/", 1)
        if not any(c["kind"] == kind and c["name"] == cname for c in chain):
            grp = next((g for k, _r, g in SUPPORTED if k == kind), None) or ""
            chain.insert(0, {"kind": kind, "name": cname, "group": grp})
            evidence.append("operator labels on the workload, %s %s confirmed to exist" % (kind, cname))

    not_in_use, unused_since = idle_dv, None
    if ex["vm_note"]:
        evidence.append(ex["vm_note"])
    # 3. mounted by the live instance while the spec says something else
    if pods and ex["vm"] is not None and (ex["vm_note"] or "").startswith("the running instance uses it"):
        others = sorted(volume_names(((ex["vm"].get("spec") or {}).get("template") or {}).get("spec"))
                        - volume_names((vmis_of(ns).get(meta(ex["vm"]).get("name")) or {}).get("spec")))
        state = "in use by the running instance, the VirtualMachine spec names %s" % (
            "another disk: %s" % ", ".join(others[:3]) if others else "other disks, not this one")
    if state is None:
        if not R["pods"].ok:
            state, certainty = "unknown: pods not read", "unknown"
        else:
            not_in_use = True
            state = "not in use now; no value that was read names it. Do not delete on this evidence"
            certainty = "unknown" if holder_unread() else "inferred"
    if not_in_use:
        made = meta(pvc).get("creationTimestamp")
        unused_since = "unknown: the cluster does not record when it was last used (claim created %s)" % (made or "at an unknown date")
        # What was read, counted from the reads: nothing is listed that was not.
        evidence.append("read: %s" % ", ".join(
            [label for k, label in HOLDER_READS if R[k].ok]
            + ["%d %s" % (n, what) for what, n in SEARCHED.items() if n]))
        evidence.append("not read: Secrets, ConfigMaps, anything outside this cluster")
        if holder_unread():
            evidence.append("not read: %s" % holder_unread())
    # No pod, and something would start it again: said, with what names it.
    named_by = None
    if R["pods"].ok and not pods:
        namers = []
        if s_owner is not None:
            namers = ["StatefulSet/%s" % meta(s_owner).get("name")]
        elif named:
            namers = [workload + (" (schedule %s)" % (named[0].get("spec") or {}).get("schedule")
                                  if named[0]["kind"] == "CronJob" else "")]
        elif state.startswith("virtual machine disk") and not ex["vm_running"]:
            namers = [workload]
        elif (state.endswith("no pod now") and chain) or not_in_use:
            # What can start a workload comes first; a record alone asks for no window.
            said = []
            if state.endswith("no pod now") and chain:
                said.append((chain[0]["kind"], "%s/%s" % (chain[0]["kind"], chain[0]["name"]), {chain[0]["group"]}))
            said += [(x.split("/")[0], x, NAMER_GROUP[x]) for x in sorted(READ_BY.get((ns, name), ()))]
            records = []
            for kind, text, groups in said:
                what_is = [record_kind(kind, g) for g in groups]
                if None in what_is and any(n == text or n.startswith(text + " ") for n in namers):
                    continue
                if None in what_is:
                    grp = next(g for g in groups if record_kind(kind, g) is None)
                    at = NAMED_AT.get((ns, name, text))
                    namers.append(("%s" if grp in CORE_GROUPS else "%%s (%s)" % grp) % text
                                  + (" in %s" % at if at else ""))
                elif text not in [t for t, _ in records]:
                    records.append((text, "storage record" if "storage record" in what_is else "record"))
            namers = namers[:3]
            if records and not namers:
                if not not_in_use:
                    evidence.insert(0, state)
                not_in_use = True
                state = "not in use now; recorded by %s (%s, not a user)" % (
                    ", ".join(t for t, _ in records[:3]),
                    "storage record" if all(w == "storage record" for _, w in records[:3]) else "record")
        if namers:
            named_by = ", ".join(namers)
            managed = r["owner"]["operator"]
            if (s_owner is not None or named) and "/" in managed and not managed.startswith("unknown"):
                named_by += " (%s)" % managed
            if not state.endswith("Do not delete on this evidence"):
                evidence.insert(0, state)
            state = "not in use now; named by %s. If it is started before the migration, it needs a window" % named_by
    # The word, and nothing that says it is the claim: not a namer, not nothing.
    in_text = None
    if not named_by and not_in_use and R["pods"].ok and not pods:
        found = sorted(TEXT_AT.get((ns, name), ()))
        if found:
            first = found[:3]
            in_text = " and ".join(
                "%s %s" % (how, ", ".join(t for k, t in first if k == kind_))
                for kind_, how in ((0, "inside a text of"), (1, "in the status of")) if any(k == kind_ for k, _ in first))
            if len(found) > 3:
                in_text += " and %d more" % (len(found) - 3)
            certainty = "unknown"
            state = "not in use now; its name also appears %s: check whether it is this claim" % in_text
    if ex["gaps"]:
        certainty = "unknown"
        evidence.append("owner chain not followed: %s" % ex["gaps"][0])

    for key_, what in (("app.kubernetes.io/name", "label app.kubernetes.io/name"),
                       ("app.kubernetes.io/instance", "label app.kubernetes.io/instance"),
                       ("app", "label app")):
        if labels(pvc).get(key_):
            evidence.append("%s=%s" % (what, labels(pvc)[key_]))
    evidence.append("created by: %s" % who_ev)
    evidence.extend(EV_BY_CLAIM.get((ns, name), [])[:3])

    details = []
    for c in chain:
        if c["group"] not in CORE_GROUPS and c["kind"] not in ("Pod",) and (c["kind"], c["group"]) != OUR_OWN:
            d = operator_detail(c["kind"], c["group"], c["name"], ns, objs)
            details.append(d)
            break
    chain_text = " -> ".join("%s/%s" % (c["kind"], c["name"]) for c in chain) or "-"
    what = workload or ("nothing" if not_in_use and not named_by and not in_text and not holder_unread() else "unknown")
    summary = "created by %s. %s. Controlled by %s. %s." % (who, what, chain_text, state)
    return collections.OrderedDict([
        ("summary", summary), ("created_by", who), ("created_by_evidence", who_ev),
        ("workload", what), ("state", state), ("chain", ["%s/%s" % (c["kind"], c["name"]) for c in chain]),
        ("chain_text", chain_text), ("certainty", certainty),
        ("evidence", (["unknown: the events of the claim were not read"] if R["events"].status == "unknown" else [])
         + evidence),
        ("not_in_use", not_in_use), ("named_by", named_by),       # names only, or None
        ("in_text", in_text),
        ("namers_unread", "unknown: %s" % holder_unread() if holder_unread() else None), ("unused_since", unused_since),
        ("operator_detail", details[0] if details else None)])


for r in rows:
    r["explanation"] = e_ = explain_claim(r)
    # State, route and cutover say the same of a claim that is only named.
    if e_["named_by"] and (r["owner"]["route"].startswith("not in use")
                           or (r["owner"]["route"].startswith("unknown") and not e_["chain"])):
        r["owner"]["route"] = "not in use now: named, needs a window if started"
    elif e_["in_text"] and r["owner"]["route"].startswith("not in use"):
        r["owner"]["route"] = "not in use now: its name is in a text or a status, check before migrating"

# ── 6c. backend, copies, replicas, where the StorageClass is written ─────────
# M. The PV says which backend holds it (backendUUID), not the driver.
BACKEND_BY_UUID = {}
for t in L("tbc"):
    info = (t.get("status") or {}).get("backendInfo") or {}
    if info.get("backendUUID"):
        BACKEND_BY_UUID[info["backendUUID"]] = info.get("backendName") or (t.get("spec") or {}).get("backendName")
for b in L("tbe"):
    if b.get("backendUUID"):
        BACKEND_BY_UUID[b["backendUUID"]] = b.get("backendName") or meta(b).get("name")


def backend_of(row):
    attrs = (((PV.get(row["volume"]) or {}).get("spec") or {}).get("csi") or {}).get("volumeAttributes") or {}
    uuid_ = attrs.get("backendUUID")
    if not uuid_:
        return None
    if uuid_ in BACKEND_BY_UUID:
        return BACKEND_BY_UUID[uuid_]
    if "unknown" in (R["tbc"].status, R["tbe"].status):
        return "unknown: the Trident backend lists are not readable"
    return "unknown: backend %s is not in the TridentBackendConfig or TridentBackend lists" % uuid_


# B. Copies this product or a backup tool left behind. In use = live data.
COPY_OWNERS = {"ReplicationSource": "VolSync", "ReplicationDestination": "VolSync",
               "DataUpload": "Velero", "DataDownload": "Velero"}
ROLE_LABEL = "trident-port.io/role"


def tool_pod(o):
    """Whether a pod or a template is a mover of this product or of a backup tool."""
    lab = labels(o)
    return (lab.get("app") == "pvc-migration" or lab.get("app.kubernetes.io/created-by") == "volsync"
            or "velero.io/data-upload" in lab or "velero.io/data-download" in lab or lab.get("createdBy") == "kanister")


WORKLOAD_READS = ("pods", "deploy", "sts", "ds", "job", "cronjob")


def in_use(row):
    """An application uses the claim now, or would when it starts."""
    ex = row["_ex"]
    key_ = (row["namespace"], row["name"])
    return bool([p for p in row["_pods"] if not tool_pod(p)]
                or (ex["sts"] is not None)
                or any(not tool_pod(o) for o in NAMED_BY_TEMPLATE.get(key_, []))
                or ex["vm"] is not None or CR_NAMES.get(key_))


def copy_of(row):
    """(tool, of what) for a claim a tool left behind, or None. A claim in use
    is data whatever its owner, labels or name say. With the pods or the
    workloads unread nobody can tell, and nothing is called a copy."""
    pvc = row["_ex"]["pvc"]
    lab, name = labels(pvc), row["name"]
    if any(R[k].status == "unknown" for k in WORKLOAD_READS) or in_use(row):
        return None
    for ref in meta(pvc).get("ownerReferences") or []:
        tool = COPY_OWNERS.get(ref.get("kind")) or ("Trident Protect" if group_of(ref.get("apiVersion")) == "protect.trident.netapp.io" else None)
        if tool:
            return tool, "%s/%s" % (ref.get("kind"), ref.get("name"))
    if lab.get("app.kubernetes.io/created-by") == "volsync":
        return "VolSync", "label app.kubernetes.io/created-by=volsync"
    if lab.get("createdBy") == "kanister":
        return "Kasten", "label createdBy=kanister"
    if lab.get("app") == "containerized-data-importer" and name.endswith("-scratch"):
        return "CDI scratch space", "label app=containerized-data-importer, name *-scratch"
    m = re.match(r"^(.*?)(%s|-tp-back(?:-[0-9a-z]+)?)$" % re.escape(DEST_SUFFIX), name)
    root = lab.get("trident-port.io/root-claim") or annos(pvc).get("trident-port.io/source-claim") or annos(pvc).get("original-pvc")
    if lab.get(ROLE_LABEL) == "destination" or m or (root and root != name and lab.get("app.kubernetes.io/managed-by") == "trident-port"):
        what = "retained source of" if m and m.group(2).startswith("-tp-back") else "destination of"
        return "Trident Port", "%s %s" % (what, root or (m.group(1) if m else "unknown claim"))
    return None


# Q/R/T. What the custom resource says.
CR_OBJ = {}


def cr_object(kind, group, name, ns):
    return custom_owner({"kind": kind, "apiVersion": group + "/v1", "name": name}, ns)


def num_of(v):
    return v if isinstance(v, int) and not isinstance(v, bool) else None


def cr_replicas(obj):
    spec = (obj or {}).get("spec") or {}
    for k in ("instances", "replicas", "members", "nodes", "replicaCount", "numberOfInstances", "size"):
        if num_of(spec.get(k)) is not None:
            return spec[k], "spec.%s" % k
    for lst, k in (("nodeSets", "count"), ("replsets", "size"), ("datacenters", "members")):
        rows_ = spec.get(lst)
        if isinstance(rows_, list) and rows_ and all(num_of((x or {}).get(k)) is not None for x in rows_):
            return sum(x[k] for x in rows_), "spec.%s[].%s" % (lst, k)
    return None, None


LEADER_LABELS = ("cnpg.io/instanceRole", "role", "spilo-role", "postgres-operator.crunchydata.com/role",
                 "redis-role", "mysql.oracle.com/cluster-role", "apps.kubedb.com/role")
PODS_BY_NS = collections.defaultdict(list)
for p in L("pods"):
    PODS_BY_NS[meta(p).get("namespace")].append(p)


def leader_of(obj, row):
    st = (obj or {}).get("status") or {}
    for k in ("currentPrimary", "primary", "master"):
        if isinstance(st.get(k), str) and st[k]:
            return st[k], "status.%s" % k
    mates = set()
    for p in row["_pods"]:
        ref = owner_of(p) or {}
        mates.add((ref.get("kind"), ref.get("name")))
    for p in PODS_BY_NS.get(row["namespace"], []):
        ref = owner_of(p) or {}
        if (ref.get("kind"), ref.get("name")) in mates:
            for k in LEADER_LABELS:
                if labels(p).get(k) in ("primary", "master", "leader", "PRIMARY"):
                    return meta(p).get("name"), "pod label %s" % k
    return None, None


SC_KEY = re.compile(r"storageclass(name)?$|^class$", re.I)


def sc_fields(node, path, out):
    if isinstance(node, dict):
        for k, v in node.items():
            p_ = path + [str(k)]
            if isinstance(v, str) and SC_KEY.search(str(k)) and (str(k) != "class" or "storage" in ".".join(path).lower()):
                out.append((".".join(p_), v))
            else:
                sc_fields(v, p_, out)
    elif isinstance(node, list):
        for v in node:
            sc_fields(v, path[:-1] + [path[-1] + "[]"] if path else path, out)


SC_REGISTRY = json.loads(os.environ.get("TP_SC_FIELDS", "") or "{}")


def registry_sc_path(kind, cr_name, claim):
    for pattern, path in SC_REGISTRY.get(kind, []):
        if pattern is None or re.match(pattern.replace("{name}", re.escape(cr_name)), claim):
            return path
    return None


def storage_class_written_in(row, cr, obj):
    ex = row["_ex"]
    if obj is not None:
        found = []
        sc_fields(obj.get("spec") or {}, ["spec"], found)
        right = [f for f, v in found if v == row["storage_class"]] or [f for f, _v in found]
        if right:
            return "%s %s: %s" % (cr["kind"], cr["name"], ", ".join(sorted(set(right))[:3]))
        path = registry_sc_path(cr["kind"], cr["name"], row["name"])
        if path:
            return "%s %s: %s (not set, the cluster default or the operator chooses)" % (cr["kind"], cr["name"], path.replace("[*]", "[]"))
        return "%s %s: no StorageClass field set in the resource" % (cr["kind"], cr["name"])
    if ex["sts"] is not None or (row["_pods"] and row["workload"].startswith("StatefulSet/")):
        return "%s volumeClaimTemplates[].spec.storageClassName" % row["workload"].split(" ")[0]
    return "PersistentVolumeClaim manifest: spec.storageClassName"


# ── where a change to the StorageClass is written for a chart, and from where ─
# A claim of a Helm release has no manifest of its own to edit: the chart
# renders it from values. A key of the values is named only when it was seen in
# values already read, with the class of the claim; never a guessed one.
def values_keys(values, storage_class):
    found = []
    if isinstance(values, dict):
        sc_fields(values, [], found)
        return sorted({f for f, v in found if v == storage_class})[:3]
    stack = []
    for line in str(values or "").splitlines():
        m = _YKEY.match(line)
        if not m:
            continue
        depth = len(m.group("ind")) + len(m.group("dash"))
        stack = [x for x in stack if x[0] < depth] + [(depth, m.group("key").strip())]
        val = (m.group("val") or "").split(" #")[0].strip().strip("'\"")
        if val == storage_class and SC_KEY.search(stack[-1][1]) and \
                (stack[-1][1] != "class" or any("storage" in k.lower() or "persist" in k.lower() for _d, k in stack[:-1])):
            found.append(".".join(k for _d, k in stack))
    return sorted(set(found))[:3]


def key_text(keys):
    return "key %s" % ", ".join(keys) if keys else "the key depends on the chart"


HR_BY = {key(h): h for h in L("fx_hr")}
KS_BY = {key(k): k for k in L("fx_ks")}


def chart_values_place(row, objs):
    """Where the StorageClass of a claim of a chart is set, or None when the
    claim is of no chart."""
    gitops, sc_name = row["owner"]["gitops"], row["storage_class"]
    release = row["owner"]["helm_release"]
    chart = next((labels(o).get("helm.sh/chart") for o in objs if labels(o).get("helm.sh/chart")), None)
    if gitops.startswith("flux-helmrelease:"):
        ref = gitops.split(":", 1)[1]
        ns, name = ref.split("/", 1) if "/" in ref else (row["namespace"], ref)
        hr = HR_BY.get((ns, name))
        keys = values_keys(((hr or {}).get("spec") or {}).get("values"), sc_name)
        return "spec.values (or valuesFrom) of HelmRelease %s/%s, %s" % (ns, name, key_text(keys))
    if gitops.startswith("argocd:"):
        app = APP_OBJ.get(gitops.split(":", 1)[1].split("/")[-1]) or {}
        spec = app.get("spec") or {}
        srcs = spec.get("sources") or ([spec["source"]] if spec.get("source") else [])
        helm = [x for x in srcs if x.get("chart") or x.get("helm") is not None]
        kinds = [(app.get("status") or {}).get("sourceType")] + list((app.get("status") or {}).get("sourceTypes") or [])
        if helm or "Helm" in kinds:
            keys = []
            for x in helm:
                h = x.get("helm") or {}
                keys += values_keys(h.get("valuesObject"), sc_name) + values_keys(h.get("values"), sc_name)
                keys += [p_.get("name") for p_ in h.get("parameters") or [] if p_.get("value") == sc_name]
            return "Helm values of Argo CD Application %s/%s, %s" % (key(app)[0], key(app)[1], key_text(sorted(set(keys))[:3]))
        return None
    if release.startswith("none"):
        return None
    if release.startswith("unknown"):
        return "Helm values of the release of namespace %s (the release name is not on the object), %s" % (row["namespace"], key_text([]))
    rns = next((annos(o).get("meta.helm.sh/release-namespace") for o in objs
                if annos(o).get("meta.helm.sh/release-namespace")), row["namespace"])
    return "Helm values of release %s/%s, chart %s, %s" % (rns, release, chart or "unknown: no helm.sh/chart label", key_text([]))


FLUX_SOURCES = {"GitRepository": "fx_git", "OCIRepository": "fx_oci", "Bucket": "fx_bucket", "HelmRepository": "fx_helmrepo"}


def flux_source(ref, ns):
    """The url (and ref) of a Flux source object, or "not readable"."""
    ref = ref or {}
    listed_ = FLUX_SOURCES.get(ref.get("kind"))
    if not listed_:
        return "not readable"
    obj = next((x for x in L(listed_) if key(x) == (ref.get("namespace") or ns, ref.get("name"))), None)
    if obj is None:
        return "not readable"
    spec = obj.get("spec") or {}
    url = spec.get("url") or ("%s/%s" % (spec.get("endpoint"), spec.get("bucketName")) if spec.get("endpoint") else None)
    if not url:
        return "not readable"
    at = spec.get("ref") or {}
    pinned = next(("%s %s" % (k, at[k]) for k in ("branch", "tag", "semver", "commit", "name", "digest") if at.get(k)), None)
    return safe_url(url) + (" (%s)" % pinned if pinned else "")


def flux_origin(gitops, namespace):
    """(repository, path or chart) of a Flux-managed claim."""
    kind, ref = gitops.split(":", 1)
    ns, name = ref.split("/", 1) if "/" in ref else (namespace, ref)
    if kind == "flux-kustomization":
        obj = KS_BY.get((ns, name))
        if obj is None:
            return "not readable", "not readable"
        spec = obj.get("spec") or {}
        return flux_source(spec.get("sourceRef"), ns), spec.get("path") or "./"
    obj = HR_BY.get((ns, name))
    if obj is None:
        return "not readable", "not readable"
    spec = obj.get("spec") or {}
    if spec.get("chartRef"):
        chart_ref = spec["chartRef"]
        return flux_source(chart_ref, ns), "%s %s" % (chart_ref.get("kind"), chart_ref.get("name"))
    chart = (spec.get("chart") or {}).get("spec") or {}
    return flux_source(chart.get("sourceRef"), ns), chart.get("chart") or "not readable"


def git_origin(row):
    gitops = row["owner"]["gitops"]
    if gitops.startswith("argocd:"):
        return argo_source(gitops)
    if gitops.startswith("flux-"):
        return flux_origin(gitops, row["namespace"])
    return "-", "-"


def argo_source(gitops):
    if not gitops.startswith("argocd:"):
        return "-", "-"
    app = APP_OBJ.get(gitops.split(":", 1)[1].split("/")[-1])
    if app is None:
        return ("unknown: the Application was not read",) * 2
    spec = app.get("spec") or {}
    srcs = spec.get("sources") or ([spec["source"]] if spec.get("source") else [])
    return ("|".join(safe_url(x.get("repoURL")) or "-" for x in srcs) or "-",
            "|".join(x.get("path") or x.get("chart") or "-" for x in srcs) or "-")


def cutover_of(row):
    r = row["owner"]["route"]
    wl = row["workload"]
    if r.startswith("not in use now: named") and not row["copy"]:
        return "a window if it is started"
    if r.startswith("not in use now: its name") and not row["copy"]:
        return "a window if it is this claim and is started"
    if r.startswith(("not in use", "not migrated")) or row["copy"]:
        return "none (not in use)"
    if r.startswith("unknown"):
        return "unknown"
    if wl.startswith("VirtualMachine"):
        return "stop the VirtualMachine"
    if "operator" in r:
        return "through the custom resource"
    if wl.startswith("CronJob/"):
        return "suspend the CronJob"
    if wl.startswith("Job/"):
        return "wait for the Job to end"
    if wl.startswith("StatefulSet/"):
        return "PV-SWAP"
    if wl.startswith(("Deployment/", "DaemonSet/")):
        return "scale-to-zero"
    return "unknown"


SNAPSHOTS = collections.Counter()
for v in L("snapshots"):
    src = ((v.get("spec") or {}).get("source") or {}).get("persistentVolumeClaimName")
    if src:
        SNAPSHOTS[(meta(v).get("namespace"), src)] += 1

for r in rows:
    gone = stale_vm(r)
    if gone:
        r["owner"]["route"] = "not migrated: VirtualMachine %s does not use it" % gone
    real = backend_of(r)
    if real:
        r["trident_backend"] = real
    hit = copy_of(r)
    r["copy"] = collections.OrderedDict([("tool", hit[0]), ("of", hit[1])]) if hit else None
    r["snapshots"] = SNAPSHOTS.get((r["namespace"], r["name"]), 0) if R["snapshots"].status != "unknown" else R["snapshots"].reason
    cr = r["operator_cr"]
    if cr and (cr["kind"], cr["group"]) == OUR_OWN:
        cr = None
    if cr is None and "/" in r["owner"]["operator"] and not r["owner"]["operator"].startswith(("unknown", "none")):
        kind_, cname_ = r["owner"]["operator"].split(" (")[0].split("/", 1)
        cr = {"kind": kind_, "name": cname_, "group": next((g for k, _x, g in SUPPORTED if k == kind_), None) or ""}
    obj = cr_object(cr["kind"], cr["group"], cr["name"], r["namespace"]) if cr and cr["group"] else None
    replicas, where = cr_replicas(obj)
    if replicas is None:
        hold = r["workload"].split(" ")[0].split("/")
        wobj = OBJ.get((hold[0], r["namespace"], hold[-1]))
        if wobj is not None and isinstance((wobj.get("spec") or {}).get("replicas"), int):
            replicas, where = wobj["spec"]["replicas"], "%s spec.replicas" % hold[0]
    r["replicas"] = replicas
    r["replicas_source"] = where
    leader, lwhere = leader_of(obj, r) if (replicas or 0) > 1 else (None, None)
    r["leader"] = leader or ("unknown: neither the custom resource nor the pod labels say" if (replicas or 0) > 1 else "-")
    r["leader_source"] = lwhere
    r["storage_class_set_in"] = storage_class_written_in(r, cr, obj)
    held = r["workload"].split(" ")[0].split("/")
    objs = [x for x in (r["_ex"]["pvc"], OBJ.get((held[0], r["namespace"], held[-1])), obj) if x]
    place = chart_values_place(r, objs)
    if place:
        # A resource of an operator that a chart renders is changed in the values too.
        r["storage_class_set_in"] = ("%s, rendered from %s" % (r["storage_class_set_in"], place)) if obj is not None else place
    if VM_KIND in CUSTOM_REFUSED and VM_KIND not in r["workload"]:
        r["storage_class_set_in"] = "%s (unknown: the VirtualMachines were not read)" % r["storage_class_set_in"]
    r["git_repo"], r["git_path"] = git_origin(r)
    r["argo_repo"], r["argo_path"] = argo_source(r["owner"]["gitops"])
    parents = []
    if obj is not None:
        up = owner_of(obj)
        if up:
            parents.append("%s/%s" % (up.get("kind"), up.get("name")))
        elif cr["kind"] == "KafkaNodePool" and labels(obj).get("strimzi.io/cluster"):
            parents.append("Kafka/%s" % labels(obj)["strimzi.io/cluster"])
    r["custom_resource"] = " <- ".join(["%s/%s" % (cr["kind"], cr["name"])] + parents) if cr else "-"
    refs = [(cr["kind"], cr["group"], cr["name"])] if cr else []
    for parent in parents:
        pkind, pname = parent.split("/", 1)
        pgroup = group_of((owner_of(obj) or {}).get("apiVersion")) if owner_of(obj) else "kafka.strimzi.io"
        refs.append((pkind, pgroup, pname))
    r["_cr_refs"] = refs
    ctl = "-"
    if r["_pods"]:
        ch = (pod_info.get(key(r["_pods"][0])) or {}).get("chain") or []
        core = [c for c in ch if c["group"] in CORE_GROUPS or c["kind"] == "StrimziPodSet"]
        ctl = "%s/%s" % (core[-1]["kind"], core[-1]["name"]) if core else ("%s/%s" % (ch[0]["kind"], ch[0]["name"]) if ch else "bare pod")
    r["pod_controller"] = ctl
    r["cutover"] = cutover_of(r)
    if r["copy"]:
        r["owner"]["route"] = "not migrated: copy left by %s" % r["copy"]["tool"]

def is_own(row):
    """This product's own volume: a Helm release of its chart or name. A copy
    it made carries managed-by trident-port, never Helm."""
    pvc = row["_ex"]["pvc"]
    lab = labels(pvc)
    ours = lab.get("app.kubernetes.io/name") == "trident-port" or re.match(r"^trident-port-[0-9]", lab.get("helm.sh/chart") or "")
    helm = lab.get("app.kubernetes.io/managed-by") == "Helm" or annos(pvc).get("meta.helm.sh/release-name")
    return bool(ours and helm and not lab.get(ROLE_LABEL))


for r in rows:
    r["product_own"] = is_own(r)
    if r["product_own"]:
        r["owner"]["route"] = "Trident Port itself, not migrated"
        r["cutover"] = "not migrated"

# A claim mounted by a file server or a provisioner that other claims live on:
# stopping it stops them. The server address of a volume leads to a Service or
# a pod of this cluster, or the provisioner name of a class to a Deployment.
SERVICE_AT = {}       # address -> (namespace, service)
for svc in L("services"):
    sns, sname = key(svc)
    spec = svc.get("spec") or {}
    addresses = [spec.get("clusterIP")] + list(spec.get("externalIPs") or []) + \
        [x.get("ip") for x in ((svc.get("status") or {}).get("loadBalancer") or {}).get("ingress") or []]
    for a_ in addresses:
        if a_ and a_ != "None":
            SERVICE_AT[a_] = (sns, sname)
    for dns in ("%s.%s" % (sname, sns), "%s.%s.svc" % (sname, sns), "%s.%s.svc.cluster.local" % (sname, sns)):
        SERVICE_AT[dns] = (sns, sname)
SVC_BY = {key(x): x for x in L("services")}
POD_IP = {(p.get("status") or {}).get("podIP"): p for p in L("pods") if (p.get("status") or {}).get("podIP")
          and not (p.get("spec") or {}).get("hostNetwork")}


def claims_of_pods(pods_):
    return {(meta(p).get("namespace"), (v.get("persistentVolumeClaim") or {}).get("claimName"))
            for p in pods_ for v in (p.get("spec") or {}).get("volumes") or [] if v.get("persistentVolumeClaim")}


def server_of(pv):
    spec = (pv or {}).get("spec") or {}
    attrs = (spec.get("csi") or {}).get("volumeAttributes") or {}
    value = (spec.get("nfs") or {}).get("server") or attrs.get("server") or (spec.get("iscsi") or {}).get("targetPortal") \
        or attrs.get("targetPortal")
    value = str(value or "").strip().rstrip(".")
    return value.rsplit(":", 1)[0] if value.count(":") == 1 else value


def claims_behind(address):
    """The claims mounted by whatever answers at an address inside the cluster."""
    if address in POD_IP:
        return claims_of_pods([POD_IP[address]])
    parts = address.split(".")
    if address.endswith((".svc", ".svc.cluster.local")) and len(parts) > 3 and parts[2] != "svc":
        address = ".".join(parts[1:])          # pod.service.namespace.svc of a headless service
    hit = SERVICE_AT.get(address)
    if not hit:
        return set()
    selector = (SVC_BY[hit].get("spec") or {}).get("selector")
    return claims_of_pods([p for p in PODS_BY_NS.get(hit[0], []) if selects(selector, labels(p))])


def selects(selector, lab):
    return bool(selector) and all(lab.get(k) == v for k, v in selector.items())


SERVES = collections.defaultdict(set)        # claim -> the claims that live on it
_behind = {}
for pvc in L("pvc"):
    pv = PV.get((pvc.get("spec") or {}).get("volumeName"))
    address = server_of(pv)
    if address:
        if address not in _behind:
            _behind[address] = claims_behind(address)
        for holder in _behind[address]:
            if holder != key(pvc):
                SERVES[holder].add("%s/%s" % key(pvc))
# A provisioner outside CSI is a Deployment of the cluster, known by its name.
_by_class = collections.defaultdict(list)
for pvc in L("pvc"):
    _by_class[(pvc.get("spec") or {}).get("storageClassName")].append(key(pvc))
for scname, sc_ in SC.items():
    provisioner = sc_.get("provisioner") or ""
    if "/" not in provisioner or provisioner.startswith("kubernetes.io/") or not _by_class.get(scname):
        continue
    tail = provisioner.rsplit("/", 1)[1]
    if len(tail) < 5:
        continue
    for d in L("deploy") + L("sts"):
        dns, dname = key(d)
        if dname == tail or (len(tail) > 6 and tail in dname):
            selector = (((d.get("spec") or {}).get("selector") or {}).get("matchLabels")) or {}
            for holder in claims_of_pods([p for p in PODS_BY_NS.get(dns, []) if selects(selector, labels(p))]):
                SERVES[holder].update("%s/%s" % other for other in _by_class[scname] if other != holder)

def first_ten(names):
    return ", ".join(names[:10]) + (" and %d more" % (len(names) - 10) if len(names) > 10 else "")


for r in rows:
    served = sorted(SERVES.get((r["namespace"], r["name"]), ()))
    r["serves_claims"] = served
    if served and not r["product_own"]:
        r["owner"]["route"] = "move those claims first: serves %d other claim(s), stopping it stops them" % len(served)
        r["cutover"] = "move those claims first"
        r["explanation"]["evidence"].append("serves %d other claim(s), stopping it stops them: %s" % (
            len(served), first_ten(served)))

COPIES = [r for r in rows if r["copy"]]
LIVE = [r for r in rows if not r["copy"] and not r["product_own"]]

# ── 6d. how each application is built ───────────────────────────────────────
# One entry per custom resource, Helm release, Argo CD application or loose
# workload, with its claims. Only fields of objects the API returns: no data,
# no environment variable, no ConfigMap, no Secret.
def app_key(r):
    ns = r["namespace"]
    o = r["owner"]
    if r["custom_resource"] != "-":
        return ("operator resource", ns, r["custom_resource"].split(" <- ")[-1])
    if not o["helm_release"].startswith(("none", "unknown")):
        return ("Helm release", ns, o["helm_release"])
    if o["gitops"].startswith(("argocd:", "flux-")):
        return ("GitOps application", ns, o["gitops"].split(":", 1)[1])
    wl = r["workload"].split(" ")[0]
    if "/" in wl and not wl.startswith("none"):
        return ("workload", ns, wl)
    return ("loose claim", ns, r["name"])


POD_AT = {(meta(p).get("namespace"), meta(p).get("name")): p for p in L("pods")}


def is_ready(p):
    st = p.get("status") or {}
    cond = next((c for c in st.get("conditions") or [] if c.get("type") == "Ready"), None)
    return st.get("phase") == "Running" and (cond is None or cond.get("status") == "True")


def holder_template(r):
    """(workload object or None, pod spec, labels) of what holds a claim."""
    kind_name = r["workload"].split(" ")[0].split("/")
    wobj = OBJ.get((kind_name[0], r["namespace"], kind_name[-1]))
    pods_ = [POD_AT[(r["namespace"], m["pod"])] for m in r["mounted_by"] if (r["namespace"], m["pod"]) in POD_AT]
    if pods_:
        return wobj, pods_[0].get("spec") or {}, labels(pods_[0])
    if wobj is not None:
        tmpl = (wobj.get("spec") or {}).get("template") or {}
        return wobj, template_spec(wobj), (tmpl.get("metadata") or {}).get("labels") or {}
    return None, {}, {}


def placement_of(spec):
    out = []
    if spec.get("nodeSelector"):
        out.append("nodeSelector %s" % ",".join(sorted(spec["nodeSelector"])))
    aff = spec.get("affinity") or {}
    for k in ("nodeAffinity", "podAffinity", "podAntiAffinity"):
        if aff.get(k):
            out.append("%s (%s)" % (k, "required" if any(x.startswith("required") for x in aff[k]) else "preferred"))
    for t in spec.get("topologySpreadConstraints") or []:
        out.append("topologySpread on %s" % t.get("topologyKey"))
    return out


FACT_KEY = re.compile(r"^(instances|replicas|members|nodes|size|replicaCount|numberOfInstances|shards|"
                      r"readyInstances|readyReplicas|availableReplicas|healthyReplicas|currentPrimary|targetPrimary|"
                      r"phase|quorum|method|number)$|synchron|syncReplica|replication\.?[fF]actor|min\.insync|quorum", re.I)
NOT_A_FACT = re.compile(r"secret|password|token|credential|annotation|label|env\b|command|args|resources|storage", re.I)


def facts_of(node, path, out, depth=0):
    if depth > 6 or len(out) >= 30:
        return
    if isinstance(node, dict):
        for k, v in node.items():
            p_ = path + [str(k)]
            if NOT_A_FACT.search(str(k)) or SECRET_KEY.search(str(k)):
                continue
            if isinstance(v, (dict, list)):
                facts_of(v, p_, out, depth + 1)
            elif FACT_KEY.search(str(k)) or any(re.search(r"synchron", x, re.I) for x in path):
                if isinstance(v, (int, float, bool)) or (isinstance(v, str) and re.match(r"^[A-Za-z0-9 ._-]{1,60}$", v)):
                    out[".".join(p_)] = v
    elif isinstance(node, list):
        for v in node[:5]:
            facts_of(v, path, out, depth + 1)


DEP_KEY = re.compile(r"zookeeper|etcd|kafka|redis|postgres|elasticsearch|bootstrapservers|.+Ref$", re.I)


def depends_of(node, path, out, depth=0):
    """References a custom resource declares to another resource or service."""
    if depth > 6 or not isinstance(node, dict):
        return
    for k, v in node.items():
        if NOT_A_FACT.search(str(k)) or SECRET_KEY.search(str(k)) or re.search(r"config", str(k), re.I):
            continue
        p_ = path + [str(k)]
        if DEP_KEY.search(str(k)):
            if isinstance(v, dict) and isinstance(v.get("name"), str):
                out.append("%s: %s" % (".".join(p_), v["name"]))
                continue
            if isinstance(v, str) and re.match(r"^[A-Za-z0-9._:,-]{1,200}$", v):
                out.append("%s: %s" % (".".join(p_), v))
                continue
        depends_of(v, p_, out, depth + 1)


def backups_of(ns, lab_names):
    out = []
    for sch in L("velero"):
        spec = sch.get("spec") or {}
        tmpl = spec.get("template") or {}
        inc = tmpl.get("includedNamespaces") or ["*"]
        if (ns not in inc and "*" not in inc) or ns in (tmpl.get("excludedNamespaces") or []):
            continue
        out.append("Velero Schedule %s (%s)%s" % (key(sch)[1], spec.get("schedule"),
                                                   ", PAUSED: no backup runs" if spec.get("paused") else ""))
    for sb in L("scheduledbackups"):
        spec = sb.get("spec") or {}
        if key(sb)[0] == ns and ((spec.get("cluster") or {}).get("name")) in lab_names:
            out.append("ScheduledBackup %s (%s)%s" % (key(sb)[1], spec.get("schedule"),
                                                      ", SUSPENDED: no backup runs" if spec.get("suspend") else ""))
    for cj in L("cronjob"):
        spec = cj.get("spec") or {}
        if key(cj)[0] == ns and re.search(r"backup|dump|snapshot", key(cj)[1], re.I):
            out.append("CronJob %s (%s), by its name%s" % (key(cj)[1], spec.get("schedule"),
                                                           ", SUSPENDED" if spec.get("suspend") else ""))
    for res, what in ((R["velero"], "Velero Schedules"), (R["scheduledbackups"], "ScheduledBackups"), (R["cronjob"], "CronJobs")):
        if res.status == "unknown":
            out.append("unknown: %s not read" % what)
    return out


def read_or(res, value, what):
    return value if res.status != "unknown" else "unknown: %s not read" % what


apps_by_key = collections.OrderedDict()
for r in LIVE:
    apps_by_key.setdefault(app_key(r), []).append(r)
APPLICATIONS = []
for (atype, ns, aname), group in apps_by_key.items():
    workloads, services, pdbs, hpas, placement, labsets = [], [], [], [], [], []
    for r in group:
        wobj, pspec, lab = holder_template(r)
        r["application"], r["application_type"] = aname, atype
        for x in placement_of(pspec):
            if x not in placement:
                placement.append(x)
        if lab and lab not in labsets:
            labsets.append(lab)
        if wobj is not None:
            w = collections.OrderedDict([("kind", wobj.get("kind")), ("name", meta(wobj).get("name")),
                                         ("replicas", (wobj.get("spec") or {}).get("replicas"))])
            if w not in workloads:
                workloads.append(w)
    for svc in L("services"):
        if key(svc)[0] == ns and any(selects((svc.get("spec") or {}).get("selector"), x) for x in labsets):
            services.append(collections.OrderedDict([
                ("name", key(svc)[1]), ("type", (svc.get("spec") or {}).get("type")),
                ("ports", [p_.get("port") for p_ in (svc.get("spec") or {}).get("ports") or []])]))
    names = {x["name"] for x in services}
    exposed = []
    for ing in L("ingress"):
        if key(ing)[0] != ns:
            continue
        for rule in (ing.get("spec") or {}).get("rules") or []:
            for path_ in (rule.get("http") or {}).get("paths") or []:
                if ((path_.get("backend") or {}).get("service") or {}).get("name") in names:
                    exposed.append("Ingress %s" % key(ing)[1])
    for route in L("routes"):
        if key(route)[0] == ns and ((route.get("spec") or {}).get("to") or {}).get("name") in names:
            exposed.append("Route %s" % key(route)[1])
    for pdb in L("pdb"):
        sel = ((pdb.get("spec") or {}).get("selector") or {}).get("matchLabels")
        if key(pdb)[0] == ns and any(selects(sel, x) for x in labsets):
            sp, st = pdb.get("spec") or {}, pdb.get("status") or {}
            pdbs.append("%s (minAvailable=%s, maxUnavailable=%s, disruptions allowed now=%s)" % (
                key(pdb)[1], sp.get("minAvailable", "-"), sp.get("maxUnavailable", "-"), st.get("disruptionsAllowed", "unknown")))
    targets = {(w["kind"], w["name"]) for w in workloads}
    for h in L("hpa"):
        ref = (h.get("spec") or {}).get("scaleTargetRef") or {}
        if key(h)[0] == ns and (ref.get("kind"), ref.get("name")) in targets:
            hpas.append("%s (%s to %s)" % (key(h)[1], (h.get("spec") or {}).get("minReplicas"), (h.get("spec") or {}).get("maxReplicas")))
    facts, depends, cr_names = collections.OrderedDict(), [], set()
    if atype == "operator resource":
        for kind_, grp, cname_ in group[0]["_cr_refs"]:
            cr_names.add(cname_)
            obj = cr_object(kind_, grp, cname_, ns) if grp else None
            if obj:
                found = collections.OrderedDict()
                facts_of(obj.get("spec") or {}, ["spec"], found)
                facts_of(obj.get("status") or {}, ["status"], found)
                facts.update(("%s %s" % (kind_, k), v) for k, v in found.items())
                depends_of(obj.get("spec") or {}, ["spec"], depends)
    replicas = [r["replicas"] for r in group if isinstance(r["replicas"], int)]
    leaders = sorted({r["leader"] for r in group if not r["leader"].startswith(("unknown", "-"))})
    APPLICATIONS.append(collections.OrderedDict([
        ("name", aname), ("type", atype), ("namespace", ns),
        ("claims", sorted(r["name"] for r in group)),
        ("provisioned_bytes", sum(r["requested_bytes"] for r in group if isinstance(r["requested_bytes"], (int, float)))),
        ("replicas", max(replicas) if replicas else None), ("leader", leaders[0] if leaders else None),
        ("pods_ready", len({(ns, m["pod"]) for r in group for m in r["mounted_by"]
                            if (ns, m["pod"]) in POD_AT and is_ready(POD_AT[(ns, m["pod"])])}) if R["pods"].ok else None),
        ("workloads", workloads),
        ("storage_classes", sorted({r["storage_class"] for r in group})),
        ("storage_class_set_in", sorted({r["storage_class_set_in"] for r in group})),
        ("gitops", sorted({r["owner"]["gitops"] for r in group})),
        ("argo_repo", sorted({r["argo_repo"] for r in group})), ("argo_path", sorted({r["argo_path"] for r in group})),
        ("placement", placement),
        ("pod_disruption_budgets", read_or(R["pdb"], pdbs, "PodDisruptionBudgets")),
        ("autoscalers", read_or(R["hpa"], hpas, "HorizontalPodAutoscalers")),
        ("services", read_or(R["services"], services, "services")),
        ("exposed_by", sorted(set(exposed)) + ["unknown: %s not read" % what for res, what in
                                               ((R["ingress"], "Ingresses"), (R["routes"], "Routes")) if res.status == "unknown"]),
        ("replication_facts", facts), ("depends_on", sorted(set(depends))),
        ("scheduled_backups", backups_of(ns, cr_names | {aname})),
        ("volume_snapshots", sum(r["snapshots"] for r in group if isinstance(r["snapshots"], int))),
    ]))
for r in rows:
    if r["copy"] or r["product_own"]:
        r["application"], r["application_type"] = "-", "-"
for r in rows:
    r.pop("_cr_refs", None)
inv["applications"] = APPLICATIONS if R["pvc"].ok else R["pvc"].reason

# What the cluster does not answer, each question once.
QUESTIONS = []


def ask(q, subjects):
    if subjects:
        QUESTIONS.append(collections.OrderedDict([("question", q), ("about", sorted(set(subjects))[:50]), ("count", len(set(subjects)))]))


_repl = [a for a in APPLICATIONS if (a["replicas"] or 0) > 1 or a["type"] == "operator resource"]
_named = lambda xs: ["%s/%s" % (a["namespace"], a["name"]) for a in xs]
ask("Which member is primary and how many replicas are in sync right now?",
    _named([a for a in _repl if not a["leader"] and not any("sync" in k.lower() for k in a["replication_facts"])]))
ask("Replication factor, minimum in sync and quorum: how many members may stop at once?",
    _named([a for a in _repl if not any(re.search(r"factor|insync|quorum|synchron|syncReplica", k, re.I) for k in a["replication_facts"])]))
ask("Is there a recent, tested backup, and made with what?", _named(APPLICATIONS))
ask("Write rate, allowed downtime and owner of the application?", _named(APPLICATIONS))
ask("Which clients use it from inside the cluster? Client configuration is not read.", _named([a for a in APPLICATIONS if a["services"]]))
ask("Who uses these claims? Not in use now does not mean unused: do not delete on this evidence.",
    ["%s/%s" % (r["namespace"], r["name"]) for r in LIVE if r["explanation"]["not_in_use"]])
ask("Do the NFSv4 ID domains of the nodes and of each SVM match, and are NFSv4 ACLs enabled on the SVM? Neither is readable through the Kubernetes API.",
    ["%s/%s" % (r["namespace"], r["name"]) for r in LIVE if "ReadWriteMany" in r["access_modes"] and r["volume_mode"] != "Block"])
if not R["pvc"].ok:
    QUESTIONS.append(collections.OrderedDict([
        ("question", "unknown: which questions stay open, because the claims were not read (%s)"
         % R["pvc"].reason), ("about", []), ("count", 0)]))
inv["open_questions"] = QUESTIONS



# optional, bounded file counts
def count_files(row):
    if row["volume_mode"] == "Block":
        return "unknown: raw block volume, it has no files"
    pods = [p for p in row["_pods"] if (p.get("status") or {}).get("phase") == "Running"]
    if not pods:
        return "unknown: the pods could not be read" if R["pods"].status == "unknown" \
            else "unknown: no running pod mounts it"
    p = pods[0]
    spec = p.get("spec") or {}
    vol = next((v.get("name") for v in spec.get("volumes") or []
                if (v.get("persistentVolumeClaim") or {}).get("claimName") == row["name"]), None)
    for c in spec.get("containers") or []:
        for vm in c.get("volumeMounts") or []:
            if vm.get("name") == vol:
                if "'" in vm.get("mountPath"):
                    return "unknown: the mount path cannot be quoted"
                # Nothing is hidden: find's own errors and its exit status come
                # back, or a count of 0 would also mean "there is no find here".
                cmd = "{ find '%s' -xdev -type f; echo \"rc=$?\" >&2; } | head -n %d | wc -l" % (vm.get("mountPath"), COUNT_CAP)
                rc, out, err = kc(["exec", "-n", row["namespace"], meta(p).get("name"), "-c", c.get("name"),
                                   "--", "sh", "-c", cmd], COUNT_TIMEOUT)
                if err == "timeout":
                    return "unknown: timeout after %ss, the count was cut off" % COUNT_TIMEOUT
                if rc != 0:
                    return "unknown: exec failed (%s)" % (explain(err, "create pods/exec", COUNT_TIMEOUT).replace("unknown: ", ""))
                try:
                    n = int(out.strip())
                except ValueError:
                    return "unknown: no find in the container"
                status = re.findall(r"^rc=(\d+)$", err, re.M)
                said = [x.strip() for x in err.splitlines() if re.search(r"\bfind\b", x)]
                capped = n >= COUNT_CAP
                failed = not capped and (bool(said) or (status[-1:] or ["?"])[0] != "0")
                if failed and not n:
                    return "unknown: find failed (%s)" % (said[0][:80] if said else "exit status %s" % (status[-1:] or ["not reported"])[0])
                found = {"files": n, "capped": capped, "cap": COUNT_CAP,
                         "method": "find -xdev -type f | head -n %d | wc -l, read-only, in the running pod" % COUNT_CAP}
                if failed:
                    found["at_least"] = "find could not read all of the volume"
                return found
    return "unknown: the mount path was not found in the pod spec"


if COUNT_FILES:
    todo = sorted(rows, key=lambda r: -(r["requested_bytes"] if isinstance(r["requested_bytes"], (int, float)) else 0))
    say("   counting files (bounded: %ds and %d files per claim, at most %d claims)" % (COUNT_TIMEOUT, COUNT_CAP, COUNT_MAX))
    for i, r in enumerate(todo):
        if i >= COUNT_MAX:
            r["file_count"] = "unknown: beyond the %d-claim budget of --count-files" % COUNT_MAX
            continue
        say("   [files %d/%d] %s/%s" % (i + 1, min(len(todo), COUNT_MAX), r["namespace"], r["name"]))
        r["file_count"] = count_files(r)
EXEC_OK = next((x["answer"] for x in perms if x["check"].startswith("create pods/exec")), "") != "no"
for r in rows:
    if isinstance(r["file_count"], str) and r["file_count"].startswith("unknown: not measured"):
        if r["volume_mode"] == "Block":
            r["file_count"] = "unknown: raw block volume, it has no files"
        elif not any((p.get("status") or {}).get("phase") == "Running" for p in r["_pods"]):
            r["file_count"] = "unknown: the pods could not be read" if R["pods"].status == "unknown" \
                else "unknown: no running pod mounts it, it cannot be counted without creating one"
        elif not EXEC_OK:
            r["file_count"] = "unknown: not measured, and --count-files needs pods/exec, which is not permitted"
for r in rows:
    r.pop("_pods", None)
    r.pop("_ex", None)

# ── 6c. the owner columns of the CSV, and what a person reads about them ────
# The CSV was written by section C with `unknown` in these columns. Here the
# owners are known, so the same file is rewritten with them: the file the
# customer sends back and the JSON say the same thing.
OWNER_COLUMNS = (("operator", "operator"), ("operatorSupported", "operator_supported"),
                 ("olmCsv", "olm_csv"), ("gitops", "gitops"), ("helmRelease", "helm_release"),
                 ("platform", "platform"), ("route", "route"), ("destNameNote", "destination_name_note"),
                ("claimState", "claimState"), ("createdBy", "createdBy"), ("controlChain", "controlChain"),
                ("certainty", "certainty"), ("evidence", "evidence"), ("copyOf", "copyOf"),
                ("replicas", "replicas"), ("leader", "leader"), ("storageClassSetIn", "storageClassSetIn"),
                ("argoRepo", "argoRepo"), ("argoPath", "argoPath"), ("pod_controller", "pod_controller"),
                ("customResource", "customResource"), ("snapshots", "snapshots"),
                ("application", "application"), ("applicationType", "applicationType"),
                ("gitRepo", "gitRepo"), ("gitPath", "gitPath"),
                ("servesClaims", "servesClaims"))
OUT_CSV = os.environ.get("TP_CSV", "")
CSV_WHY = None
if OUT_CSV and os.path.exists(OUT_CSV):
    try:
        import csv as _csv
        with open(OUT_CSV, newline="") as fh:
            table = list(_csv.reader(fh))
        head = table[0] if table else []
        idx = {c: head.index(c) for c, _ in OWNER_COLUMNS if c in head}
        by_claim = {}
        for r in rows:
            e = r["explanation"]
            by_claim[(r["namespace"], r["name"])] = dict(
                r["owner"], claimState=e["state"], createdBy=e["created_by"], controlChain=e["chain_text"],
                certainty=e["certainty"], evidence=" | ".join(e["evidence"][:6]),
                copyOf="%s: %s" % (r["copy"]["tool"], r["copy"]["of"]) if r["copy"] else "-",
                replicas="-" if r["replicas"] is None else str(r["replicas"]), leader=r["leader"],
                storageClassSetIn=r["storage_class_set_in"], argoRepo=r["argo_repo"], argoPath=r["argo_path"],
                pod_controller=r["pod_controller"], customResource=r["custom_resource"], snapshots=str(r["snapshots"]),
                application=r.get("application", "-"), applicationType=r.get("application_type", "-"),
                gitRepo=r["git_repo"], gitPath=r["git_path"],
                servesClaims=first_ten(r["serves_claims"]) or "-")
        rowmap = {(r["namespace"], r["name"]): r for r in rows}
        if idx and "namespace" in head and "claim" in head:
            ni, ci = head.index("namespace"), head.index("claim")
            for line in table[1:]:
                own = by_claim.get((line[ni], line[ci]))
                if own is None:
                    continue
                for col, k in OWNER_COLUMNS:
                    if col in idx and idx[col] < len(line):
                        line[idx[col]] = own[k]
                row_ = rowmap[(line[ni], line[ci])]
                at = {c: head.index(c) for c in ("size", "holder", "ownerKind", "cutover", "tridentBackend") if c in head}
                if "size" in at and qty(line[at["size"]]) is not None:
                    line[at["size"]] = "%sGi" % ("%.2f" % (qty(line[at["size"]]) / GIB)).rstrip("0").rstrip(".")
                if "holder" in at and line[at["holder"]] == "-" and "/" in row_["workload"] and not row_["copy"]:
                    line[at["holder"]] = row_["workload"].split(" ")[0]
                    line[at["ownerKind"]] = row_["workload"].split("/")[0]
                if "cutover" in at and (line[at["cutover"]] in ("-", "unknown") or row_["product_own"] or row_["copy"]
                                        or row_["serves_claims"] or row_["owner"]["route"].startswith(("not migrated", "not in use"))):
                    line[at["cutover"]] = row_["cutover"]
                if "tridentBackend" in at and row_.get("trident_backend"):
                    line[at["tridentBackend"]] = row_["trident_backend"]
                LOOSE[0] = needs_custom(row_)
                for i, column in enumerate(head):
                    # "-" is the answer for a class that is not Trident's.
                    if column == "tridentBackend" and not_trident(row_["storage_class"]):
                        continue
                    if column == "operatorSupported" and "operator" in head \
                            and "/" in line[head.index("operator")] \
                            and line[head.index("operator")].partition("/")[0] not in SUP_KINDS:
                        continue
                    if i < len(line):
                        line[i] = masked(line[i], column)
                        # An owner that is named is named: no tail on it.
                        named_ = column in ("operator", "operatorSupported") and "operator" in head \
                            and "/" in line[head.index("operator")] and not line[head.index("operator")].startswith("unknown")
                        if column in CONCLUDED and not named_ and not_read("who", "git") and not line[i].startswith("unknown"):
                            line[i] = "%s (%s)" % (line[i], not_read("who", "git"))
            LOOSE[0] = None
            tmp = OUT_CSV + ".tmp"
            with open(tmp, "w", newline="") as fh:
                fh.write(",".join(table[0]) + "\n")        # the header stays as section C wrote it
                _csv.writer(fh, quoting=_csv.QUOTE_ALL, lineterminator="\n").writerows(
                    [[" ".join(c.splitlines()) for c in line] for line in table[1:]])
            os.replace(tmp, OUT_CSV)
    except Exception as exc:
        CSV_WHY = "the owner columns of %s stay `unknown`: %s" % (OUT_CSV, exc)
        say("   unknown: " + CSV_WHY)


# ── 7. StatefulSets with volumeClaimTemplates ───────────────────────────────
sts_rows = []
for s in L("sts"):
    ns, name = key(s)
    if nsf and ns not in nsf:
        continue
    vcts = (s.get("spec") or {}).get("volumeClaimTemplates") or []
    if not vcts:
        continue
    if (s.get("spec") or {}).get("replicas") == 0 and not any(
            sts_for_claim(ns, k[1]) is s for k in map(key, L("pvc")) if k[0] == ns):
        continue
    ch, last = chain_of(s)
    cr = next((c for c in ch if c["group"] not in CORE_GROUPS), None)
    git = gitops_of(s)
    if cr:
        manager = "operator: %s.%s/%s" % (cr["kind"], cr["group"], cr["name"])
    elif git["manager"] in ("argocd", "flux-kustomization", "flux-helmrelease"):
        manager = "gitops: %s %s" % (git["manager"], git.get("app", ""))
    elif git["manager"] == "helm":
        manager = "helm release %s (no GitOps tracking)" % git.get("app", "")
    else:
        manager = "nobody"
    sts_rows.append(collections.OrderedDict([
        ("namespace", ns), ("name", name), ("replicas", (s.get("spec") or {}).get("replicas")),
        ("templates", [{"name": meta(t).get("name"),
                        "storage_class": (t.get("spec") or {}).get("storageClassName") or "unknown: none",
                        "requested": (((t.get("spec") or {}).get("resources") or {}).get("requests") or {}).get("storage"),
                        "volume_mode": (t.get("spec") or {}).get("volumeMode") or "Filesystem"} for t in vcts]),
        ("managed_by", manager), ("gitops", git),
        ("next_step", "volumeClaimTemplates are immutable: the cutover goes through `tp gitops sts-vct` (PV-swap), not a patch"),
    ]))

# ── 8. Argo CD and Flux ─────────────────────────────────────────────────────
SRC_ORDER = ("Plugin", "Helm", "Kustomize", "Directory")


def src_kind(s):
    if not isinstance(s, dict):
        return "unknown"
    if s.get("plugin") is not None:
        return "Plugin"
    if s.get("chart") or s.get("helm") is not None:
        return "Helm"
    if s.get("kustomize") is not None:
        return "Kustomize"
    return "Directory"


def srcs_of(spec):
    if isinstance(spec.get("sources"), list) and spec["sources"]:
        return spec["sources"]
    if isinstance(spec.get("source"), dict):
        return [spec["source"]]
    return []


argo = collections.OrderedDict()
argo_apps = []
if R["apps"].ok:
    app_names = {key(a) for a in R["apps"].items}
    for a in R["apps"].items:
        ns, name = key(a)
        spec, status = a.get("spec") or {}, a.get("status") or {}
        srcs = srcs_of(spec)
        pol = spec.get("syncPolicy") or {}
        auto = pol.get("automated")
        res = status.get("resources") or []
        res_ns = sorted({r.get("namespace") for r in res if r.get("namespace")})
        kinds_h = collections.Counter(r.get("kind") for r in res)
        owner = owner_of(a)
        gen = ({"kind": owner.get("kind"), "name": owner.get("name")}
               if owner and owner.get("kind") == "ApplicationSet" else None)
        dest = spec.get("destination") or {}
        argo_apps.append(collections.OrderedDict([
            ("namespace", ns), ("name", name), ("project", spec.get("project")),
            ("source_kinds", [src_kind(s) for s in srcs] or ["unknown: no source"]),
            ("multi_source", len(srcs) > 1),
            ("sources", [{"kind": src_kind(s), "repo": safe_url(s.get("repoURL")), "path": s.get("path"),
                          "chart": s.get("chart"), "target_revision": s.get("targetRevision")} for s in srcs]),
            ("sync_policy", {"automated": auto is not None, "self_heal": bool((auto or {}).get("selfHeal")),
                             "prune": bool((auto or {}).get("prune")), "sync_options": sync_options(pol.get("syncOptions"))}),
            ("generated_by_applicationset", gen),
            ("is_app_of_apps", kinds_h.get("Application", 0) > 0),
            ("child_applications", kinds_h.get("Application", 0)),
            ("destination", {"server": safe_url(dest.get("server")), "name": dest.get("name"), "namespace": dest.get("namespace")}),
            ("managed_namespaces", sorted(set(res_ns) | ({dest.get("namespace")} if dest.get("namespace") else set()))),
            ("managed_resources", len(res) if res else "unknown: status.resources empty or not reported"),
            ("manages_kinds", dict(kinds_h.most_common(12))),
            ("manages_pvc", kinds_h.get("PersistentVolumeClaim", 0) > 0),
            ("manages_statefulset", kinds_h.get("StatefulSet", 0) > 0),
            ("cascade_delete_finalizer", any("resources-finalizer" in f for f in meta(a).get("finalizers") or [])),
            ("sync_status", (status.get("sync") or {}).get("status")),
            ("health_status", (status.get("health") or {}).get("status")),
        ]))
    child_of = {}
    for ap in argo_apps:
        if ap["is_app_of_apps"]:
            for r in (next(a for a in R["apps"].items if key(a) == (ap["namespace"], ap["name"])).get("status") or {}).get("resources") or []:
                if r.get("kind") == "Application":
                    child_of[(r.get("namespace") or ap["namespace"], r.get("name"))] = ap["name"]
    for ap in argo_apps:
        ap["app_of_apps_parent"] = child_of.get((ap["namespace"], ap["name"]))
argo_sets = []
for s in L("appsets"):
    ns, name = key(s)
    spec = s.get("spec") or {}
    gens = []
    for g in spec.get("generators") or []:
        gens += [k for k in g if k != "selector"]
    tmpl = ((spec.get("template") or {}).get("spec")) or {}
    argo_sets.append(collections.OrderedDict([
        ("namespace", ns), ("name", name), ("generators", gens or ["unknown"]),
        ("template_source_kinds", [src_kind(x) for x in srcs_of(tmpl)] or ["unknown"]),
        ("generated_applications", sum(1 for ap in argo_apps if (ap["generated_by_applicationset"] or {}).get("name") == name)),
        ("preserve_resources_on_deletion", bool((spec.get("syncPolicy") or {}).get("preserveResourcesOnDeletion"))),
    ]))
argo_versions = sorted({(c.get("image") or "").rsplit(":", 1)[-1]
                        for kname in ("sts", "deploy") for w in L(kname)
                        for c in ((w.get("spec") or {}).get("template") or {}).get("spec", {}).get("containers", [])
                        if re.search(r"argocd|argo-cd", c.get("image") or "") and ":" in (c.get("image") or "")
                        and "application-controller" in meta(w).get("name", "")})
argo_ns = collections.Counter(a["namespace"] for a in argo_apps)
inv["gitops"] = collections.OrderedDict([
    ("argocd", collections.OrderedDict([
        ("applications_status", "ok" if R["apps"].ok else R["apps"].say("not installed")),
        ("applicationsets_status", "ok" if R["appsets"].ok else R["appsets"].say("not installed")),
        ("argo_namespaces", dict(argo_ns)),
        ("openshift_gitops_present", "openshift-gitops" in argo_ns or any(meta(x).get("namespace") == "openshift-gitops" for x in L("argocd_cr"))),
        ("argocd_instances", [{"namespace": meta(x).get("namespace"), "name": meta(x).get("name")} for x in L("argocd_cr")]
         if R["argocd_cr"].ok else R["argocd_cr"].say("not installed (operator ArgoCD CR)")),
        ("application_controller_versions", argo_versions or "unknown: controller image not found among readable workloads"),
        ("applications", argo_apps if R["apps"].ok else R["apps"].say("not installed")),
        ("applicationsets", argo_sets if R["appsets"].ok else R["appsets"].say("not installed")),
        ("secrets_note", "repository credentials are never read; URLs have any user:token@ removed"),
    ])),
])
fx_ks = [collections.OrderedDict([
    ("namespace", key(k)[0]), ("name", key(k)[1]), ("path", (k.get("spec") or {}).get("path")),
    ("source", "%s/%s" % ((k.get("spec") or {}).get("sourceRef", {}).get("kind"), (k.get("spec") or {}).get("sourceRef", {}).get("name"))),
    ("prune", bool((k.get("spec") or {}).get("prune"))), ("suspended", bool((k.get("spec") or {}).get("suspend"))),
    ("target_namespace", (k.get("spec") or {}).get("targetNamespace")),
    ("inventory_entries", len(((k.get("status") or {}).get("inventory") or {}).get("entries") or []))]) for k in L("fx_ks")]
fx_hr = [collections.OrderedDict([
    ("namespace", key(h)[0]), ("name", key(h)[1]),
    ("chart", ((h.get("spec") or {}).get("chart") or {}).get("spec", {}).get("chart") or ((h.get("spec") or {}).get("chartRef") or {}).get("name")),
    ("version", ((h.get("spec") or {}).get("chart") or {}).get("spec", {}).get("version")),
    ("source", "%s/%s" % ((((h.get("spec") or {}).get("chart") or {}).get("spec") or {}).get("sourceRef", {}).get("kind"),
                          (((h.get("spec") or {}).get("chart") or {}).get("spec") or {}).get("sourceRef", {}).get("name"))),
    ("target_namespace", (h.get("spec") or {}).get("targetNamespace")), ("suspended", bool((h.get("spec") or {}).get("suspend")))]) for h in L("fx_hr")]
fx_git = [{"namespace": key(g)[0], "name": key(g)[1], "url": safe_url((g.get("spec") or {}).get("url")),
           "branch": ((g.get("spec") or {}).get("ref") or {}).get("branch")} for g in L("fx_git")]
inv["gitops"]["flux"] = collections.OrderedDict([
    ("kustomizations", fx_ks if R["fx_ks"].ok else R["fx_ks"].say("not installed")),
    ("helmreleases", fx_hr if R["fx_hr"].ok else R["fx_hr"].say("not installed")),
    ("gitrepositories", fx_git if R["fx_git"].ok else R["fx_git"].say("not installed")),
])

# ── 9. nodes: the 70/80 gate ────────────────────────────────────────────────
req_by_node = collections.defaultdict(lambda: {"cpu": 0, "mem": 0, "pods": 0})
for p in L("pods"):
    node = (p.get("spec") or {}).get("nodeName")
    if not node or (p.get("status") or {}).get("phase") in ("Succeeded", "Failed"):
        continue
    acc = req_by_node[node]
    acc["pods"] += 1
    for c in (p.get("spec") or {}).get("containers") or []:
        rq = ((c.get("resources") or {}).get("requests")) or {}
        acc["cpu"] += cpu_m(rq.get("cpu")) or 0
        acc["mem"] += qty(rq.get("memory")) or 0
usage = {}
if R["metrics"].ok:
    for m in (R["metrics"].items[0].get("items") or []):
        usage[meta(m).get("name")] = m.get("usage") or {}
node_rows = []
pods_read = R["pods"].ok
for n in L("nodes"):
    nm = meta(n).get("name")
    al = (n.get("status") or {}).get("allocatable") or {}
    acpu, amem, apods = cpu_m(al.get("cpu")), qty(al.get("memory")), qty(al.get("pods"))
    rq = req_by_node.get(nm, {"cpu": 0, "mem": 0, "pods": 0})
    u = usage.get(nm) or {}
    st = STATS.get(nm)
    nfs = (st or {}).get("node", {}).get("fs") or {}
    why_usage = R["metrics"].reason if not R["metrics"].ok else "unknown: node absent from the metrics API"
    pct = lambda a, b: (round(100.0 * a / b, 1) if a is not None and b else None)
    node_rows.append(collections.OrderedDict([
        ("name", nm), ("roles", sorted(k.split("/", 1)[1] for k in labels(n) if k.startswith("node-role.kubernetes.io/"))),
        ("kubelet", ((n.get("status") or {}).get("nodeInfo") or {}).get("kubeletVersion")),
        ("allocatable_cpu_m", acpu), ("allocatable_memory_bytes", amem), ("allocatable_pods", apods),
        ("allocatable_ephemeral_bytes", qty(al.get("ephemeral-storage"))),
        ("requests_cpu_m", rq["cpu"] if pods_read else R["pods"].reason),
        ("requests_memory_bytes", rq["mem"] if pods_read else R["pods"].reason),
        ("requests_cpu_pct", pct(rq["cpu"], acpu) if pods_read else R["pods"].reason),
        ("requests_memory_pct", pct(rq["mem"], amem) if pods_read else R["pods"].reason),
        ("pods", rq["pods"] if pods_read else R["pods"].reason),
        ("pods_pct", pct(rq["pods"], apods) if pods_read else R["pods"].reason),
        ("usage_cpu_m", cpu_m(u.get("cpu")) if u else why_usage),
        ("usage_memory_bytes", qty(u.get("memory")) if u else why_usage),
        ("usage_cpu_pct", pct(cpu_m(u.get("cpu")), acpu) if u else why_usage),
        ("usage_memory_pct", pct(qty(u.get("memory")), amem) if u else why_usage),
        ("disk_capacity_bytes", nfs.get("capacityBytes") if st else STATS_ERR.get(nm) or STATS_WHY or ("unknown: the pods could not be read" if R["pods"].status == "unknown" else "unknown: not asked, no claim is mounted there" if nm not in MOUNTING else "unknown: not asked, over the node cap" if nm in NOT_ASKED else "unknown: no node statistics")),
        ("disk_available_bytes", nfs.get("availableBytes") if st else STATS_ERR.get(nm) or STATS_WHY or ("unknown: the pods could not be read" if R["pods"].status == "unknown" else "unknown: not asked, no claim is mounted there" if nm not in MOUNTING else "unknown: not asked, over the node cap" if nm in NOT_ASKED else "unknown: no node statistics")),
        ("unschedulable", bool((n.get("spec") or {}).get("unschedulable"))),
    ]))
inv["nodes"] = node_rows if R["nodes"].ok else R["nodes"].reason

# ── 10. OpenShift ───────────────────────────────────────────────────────────
is_os = R["secapi"].ok or R["cv"].ok
sccs = [meta(s).get("name") for s in L("scc")]
osv = None
if R["cv"].ok and R["cv"].items:
    cv = R["cv"].items[0]
    osv = ((cv.get("status") or {}).get("desired") or {}).get("version")
    cid = (cv.get("spec") or {}).get("clusterID")
    inv["license"]["openshift_cluster_id"] = cid
elif R["cv"].status == "unknown":
    inv["license"]["openshift_cluster_id"] = R["cv"].reason
inv["platform"] = collections.OrderedDict([
    ("kubernetes_version", k8s_version or SECTIONS["k8s_version"].get("reason")),
    ("platform", "openshift" if is_os else ("kubernetes" if R["secapi"].status == "absent" else "unknown: security.openshift.io API not readable")),
    ("openshift_version", osv if osv else (R["cv"].say("not OpenShift") if not R["cv"].ok else "unknown: no version in ClusterVersion")),
    ("security_api_security_openshift_io_v1", "present" if R["secapi"].ok else R["secapi"].say("not installed")),
    ("sccs", sccs if R["scc"].ok else R["scc"].say("not OpenShift")),
    ("scc_anyuid", ("available" if "anyuid" in sccs else "not found") if R["scc"].ok else R["scc"].say("not OpenShift")),
    ("scc_hostmount_anyuid", ("available" if "hostmount-anyuid" in sccs else "not found") if R["scc"].ok else R["scc"].say("not OpenShift")),
    ("scc_privileged", ("available" if "privileged" in sccs else "not found") if R["scc"].ok else R["scc"].say("not OpenShift")),
])
ns_rows = L("namespaces")
psa = collections.Counter(labels(n).get("pod-security.kubernetes.io/enforce", "unset") for n in ns_rows)
inv["platform"]["pod_security_enforce"] = dict(psa) if R["namespaces"].ok else R["namespaces"].reason

# ── 11. Trident and the destination ─────────────────────────────────────────
tbc_rows = []
for t in L("tbc"):
    sp = t.get("spec") or {}
    drv = sp.get("storageDriverName")
    san = sp.get("sanType")
    if drv and "san" in drv:
        proto = {"nvme": "NVMe/TCP", "fcp": "FCP"}.get(str(san).lower(), "iSCSI")
    elif drv and "nas" in drv:
        proto = "SMB/CIFS" if str(sp.get("nasType", "")).lower() == "smb" else "NFS"
    else:
        proto = "unknown: driver %s" % drv
    tbc_rows.append(collections.OrderedDict([
        ("namespace", key(t)[0]), ("name", key(t)[1]), ("backend_name", sp.get("backendName")),
        ("driver", drv), ("protocol", proto), ("svm", sp.get("svm")),
        ("management_lif", sp.get("managementLIF")), ("data_lif", sp.get("dataLIF")),
        ("storage_prefix", sp.get("storagePrefix")),
        ("credentials_secret", (sp.get("credentials") or {}).get("name")),
        ("phase", (t.get("status") or {}).get("phase")), ("state", (t.get("status") or {}).get("lastOperationStatus")),
    ]))
be_rows = [{"name": b.get("backendName") or meta(b).get("name"), "state": b.get("state"), "online": b.get("online"),
            "user_state": b.get("userState")} for b in L("tbe")]
tver = None
for v in L("tver"):
    tver = v.get("trident_version") or tver
if not tver:
    for kname in ("deploy",):
        for w in L(kname):
            if meta(w).get("name") == "trident-controller" or meta(w).get("name") == "trident-operator":
                for c in ((w.get("spec") or {}).get("template") or {}).get("spec", {}).get("containers", []):
                    img = c.get("image") or ""
                    if "trident" not in img:
                        continue
                    base, _, digest = img.partition("@")
                    if ":" in base.rsplit("/", 1)[-1]:
                        tver = base.rsplit(":", 1)[-1] + " (image tag)"
                    elif digest and tver is None:
                        # A digest names an image, not a version.
                        tver = "unknown (image digest %s…%s)" % (
                            digest.split(":")[-1][:6],
                            "" if R["tver"].ok or R["tver"].status == "absent" else "; TridentVersion list: " + R["tver"].reason.replace("unknown: ", ""))
trident_sc = [collections.OrderedDict([
    ("name", n), ("backend_type", (s.get("parameters") or {}).get("backendType")),
    ("reclaim_policy", s.get("reclaimPolicy")), ("allow_expansion", s.get("allowVolumeExpansion")),
    ("volume_binding", s.get("volumeBindingMode"))])
    for n, s in SC.items() if s.get("provisioner") == "csi.trident.netapp.io"]
inv["trident"] = collections.OrderedDict([
    ("installed", bool(tver or tbc_rows or trident_sc or any(c["name"] == "tridentorchestrators.trident.netapp.io" for c in crds))
     if R["sc"].ok else R["sc"].reason),
    ("version", tver or ("unknown: not installed, or TridentVersion / trident deployment unreadable"
                         if R["tver"].ok or R["tver"].status == "absent" else R["tver"].reason)),
    ("backend_configs", tbc_rows if R["tbc"].ok else R["tbc"].say("not installed")),
    ("backends", be_rows if R["tbe"].ok else R["tbe"].say("not installed")),
    ("storage_classes", trident_sc if R["sc"].ok else R["sc"].reason),
    ("volume_snapshot_classes", [{"name": meta(v).get("name"), "driver": v.get("driver"), "deletion_policy": v.get("deletionPolicy")} for v in L("vsc")]
     if R["vsc"].ok else R["vsc"].say("not installed (snapshot CRDs absent)")),
    ("csi_drivers", sorted(meta(d).get("name") for d in L("csidriver")) if R["csidriver"].ok else R["csidriver"].reason),
])

# Mount options are free text and an SMB class can carry user= and password=.
# Only these keep their value. Of any other, only the name is written.
MOUNT_WITH_VALUE = ("vers", "nfsvers", "minorversion", "proto", "mountproto", "port", "nconnect", "rsize", "wsize",
                    "timeo", "retrans", "actimeo", "acregmin", "acregmax", "acdirmin", "acdirmax", "lookupcache",
                    "sec", "file_mode", "dir_mode", "uid", "gid", "cache")


def mount_option(text):
    name, eq, value = str(text).strip().partition("=")
    name = name.strip()
    if not eq:
        return name if re.match(r"^[A-Za-z_][A-Za-z0-9_.-]{0,30}$", name) else REDACTED
    if name in MOUNT_WITH_VALUE and re.match(r"^[A-Za-z0-9.]{1,20}$", value):
        return "%s=%s" % (name, value)
    return "%s=%s" % (name, REDACTED)


sc_view = [collections.OrderedDict([
    ("name", n), ("provisioner", s_.get("provisioner")), ("reclaim_policy", s_.get("reclaimPolicy")),
    ("mount_options", [mount_option(o) for part in s_.get("mountOptions") or [] for o in str(part).split(",")]),
    ("parameters", collections.OrderedDict((k, v) for k, v in (s_.get("parameters") or {}).items()
                                           if k in ("backendType", "storagePools", "selector", "fsType", "sanType",
                                                    "csi.storage.k8s.io/fstype", "nasType", "provisioningType",
                                                    "snapshots", "clones", "encryption", "media")))])
    for n, s_ in SC.items()]
inv["storage_classes"] = sc_view if R["sc"].ok else R["sc"].reason


def listed(res, view):
    return [view(x) for x in res.items] if res.ok else res.say("not installed")


def datasource_view(d):
    src = (d.get("spec") or {}).get("source") or {}
    ref = src.get("pvc") or src.get("snapshot") or {}
    return collections.OrderedDict([("namespace", key(d)[0]), ("name", key(d)[1]),
                                    ("source_kind", "pvc" if src.get("pvc") else "snapshot" if src.get("snapshot") else "unknown"),
                                    ("source", "%s/%s" % (ref.get("namespace") or key(d)[0], ref.get("name")) if ref else "-")])


inv["images_and_snapshots"] = collections.OrderedDict([
    ("data_sources", listed(R["datasources"], datasource_view)),
    ("data_import_crons", listed(R["importcrons"], lambda d: collections.OrderedDict([
        ("namespace", key(d)[0]), ("name", key(d)[1]), ("data_source", (d.get("spec") or {}).get("managedDataSource")),
        ("schedule", (d.get("spec") or {}).get("schedule"))]))),
    ("volume_snapshots", listed(R["snapshots"], lambda v: collections.OrderedDict([
        ("namespace", key(v)[0]), ("name", key(v)[1]),
        ("source_claim", ((v.get("spec") or {}).get("source") or {}).get("persistentVolumeClaimName")),
        ("ready", (v.get("status") or {}).get("readyToUse"))]))),
    ("note", "snapshots and golden images are not volumes of an application: a claim copy does not carry them"),
])

# ── 12. network and deployment ──────────────────────────────────────────────
PUBLIC = ("docker.io", "quay.io", "ghcr.io", "registry.k8s.io", "k8s.gcr.io", "gcr.io", "mcr.microsoft.com",
          "registry.redhat.io", "registry.access.redhat.com", "public.ecr.aws", "docker.elastic.co", "gitlab.com")


def reg_host(img):
    first = img.split("/", 1)[0] if "/" in img else ""
    if first and ("." in first or ":" in first or first == "localhost"):
        return first
    return "docker.io"


hosts = collections.Counter()
for p in L("pods"):
    for im in pod_images(p):
        if im:
            hosts[reg_host(im)] += 1
pull_secrets = collections.Counter()
for p in L("pods"):
    for s in (p.get("spec") or {}).get("imagePullSecrets") or []:
        pull_secrets[re.sub(r"-dockercfg-[a-z0-9]+$", "-dockercfg-*", re.sub(r"-token-[a-z0-9]+$", "-token-*", s.get("name") or ""))] += 1
svc_np = [("%s/%s" % key(s), (s.get("spec") or {}).get("type")) for s in L("services")
          if (s.get("spec") or {}).get("type") in ("NodePort", "LoadBalancer")]
mirrors = []
for m in L("idms") + L("icsp"):
    for e in (m.get("spec") or {}).get("imageDigestMirrors") or (m.get("spec") or {}).get("repositoryDigestMirrors") or []:
        mirrors.append({"source": e.get("source"), "mirrors": [redact_url(x) for x in e.get("mirrors") or []]})
px = (L("proxy")[0].get("spec") or {}) if R["proxy"].ok and R["proxy"].items else {}
imgcfg = (L("imgcfg")[0].get("spec") or {}) if R["imgcfg"].ok and R["imgcfg"].items else {}
private_hosts = sorted(h for h in hosts if not any(h == x or h.endswith("." + x) for x in PUBLIC))
public_hosts = sorted(h for h in hosts if h not in private_hosts)
if not R["pods"].ok:
    darksite = R["pods"].reason
elif not hosts:
    darksite = "unknown: no pod images to judge from"
elif public_hosts and not mirrors and "unknown" in (R["idms"].status, R["icsp"].status):
    darksite = "unknown: the image mirror rules were not read, pods pull from public registries (%s)" % ", ".join(public_hosts[:4])
elif public_hosts and not mirrors:
    darksite = "not evident: pods pull from public registries (%s)" % ", ".join(public_hosts[:4])
elif mirrors:
    darksite = "likely: image mirror rules exist (%d)" % len(mirrors)
else:
    darksite = "likely (heuristic): every image comes from a private registry"
inv["network"] = collections.OrderedDict([
    ("registry_hosts_in_use", dict(hosts.most_common(20)) if R["pods"].ok else R["pods"].reason),
    ("private_registry_hosts", private_hosts if R["pods"].ok else R["pods"].reason),
    ("darksite", darksite),
    ("image_mirror_rules", mirrors if (R["idms"].ok or R["icsp"].ok) else "unknown: " + (R["idms"].reason if R["idms"].status == "unknown" else "not OpenShift or no mirror API")),
    ("image_registry_restrictions", {k: imgcfg.get("registrySources", {}).get(k) for k in ("allowedRegistries", "blockedRegistries", "insecureRegistries")
                                     if (imgcfg.get("registrySources") or {}).get(k)} if R["imgcfg"].ok else R["imgcfg"].say("not OpenShift")),
    ("proxy", {"http": redact_url(px.get("httpProxy")), "https": redact_url(px.get("httpsProxy")), "no_proxy": px.get("noProxy")}
     if R["proxy"].ok and px else (R["proxy"].say("unknown: a vanilla Kubernetes proxy is not readable through the API")
                                   if not R["proxy"].ok else "none configured")),
    ("image_pull_secret_names", dict(pull_secrets.most_common(20)) if R["pods"].ok else R["pods"].reason),
    ("nodeport_or_loadbalancer_services", {"count": len(svc_np), "first": svc_np[:20]} if R["services"].ok else R["services"].reason),
    ("routes", {"count": len(L("routes"))} if R["routes"].ok else R["routes"].say("not OpenShift")),
    ("ingresses", {"count": len(L("ingress"))} if R["ingress"].ok else R["ingress"].reason),
])

# ── 13. SMB, operators, summary of PVC risks ────────────────────────────────
smb_pvs = [meta(p).get("name") for p in L("pv") if smb_kind(pv_driver(p), p, SC.get((p.get("spec") or {}).get("storageClassName")))]
smb_scs = [n for n, s in SC.items() if smb_kind(s.get("provisioner"), None, s)]
smb_rows = [{"claim": "%s/%s" % (r["namespace"], r["name"]), "why": r["smb"]} for r in rows if r["smb"]]
inv["smb"] = collections.OrderedDict([
    ("claims", smb_rows if R["pvc"].ok else R["pvc"].reason),
    ("persistent_volumes", smb_pvs if R["pv"].ok else R["pv"].reason),
    ("storage_classes", smb_scs if R["sc"].ok else R["sc"].reason),
    ("note", "SMB/CIFS claims take another route; they are listed, not planned, here"),
])
csv_unsupported = [x for x in csvs if not any(k in SUP_KINDS for k in x["owns"])]
inv["operators"] = collections.OrderedDict([
    ("supported_present", op_present if R["crd"].ok else R["crd"].reason),
    ("supported_origin", "the product operator registry (embedded in tp-pre.sh as TP_REGISTRY_CRDS)"),
    ("unsupported_owning_claims", [{"kind": k, "claims": v["claims"], "namespaces": sorted(v["namespaces"])}
                                   for k, v in unsupported_owners.items()]
     if (R["pvc"].ok and R["pods"].ok) else "unknown: " + (R["pods"].reason or R["pvc"].reason)),
    ("olm_operators_not_supported", [{"name": x["name"], "version": x["version"], "namespace": x["namespace"]} for x in csv_unsupported]
     if R["csv"].ok else R["csv"].say("not OpenShift/OLM")),
    ("crd_groups", {g: sorted({c["kind"] for c in crds if c["group"] == g})
                    for g in sorted({c["group"] for c in crds})
                    if not (g.endswith("k8s.io") or g.endswith("openshift.io") or g.endswith("kubernetes.io"))}
     if R["crd"].ok else R["crd"].reason),
])

# The operators that own claims, as the claims table says it: the same owner and
# support verdict, so the two parts of this report cannot disagree. It names only
# operators that own a claim; whether others are installed is the CRD list above.
owning = collections.OrderedDict()
for _r in rows:
    _op = _r["owner"]["operator"]
    if _r["owner"]["operator_supported"] in ("yes", "no") and "/" in _op and not _op.startswith("unknown"):
        _k = _op.split("/", 1)[0]
        _e = owning.setdefault(_k, {"kind": _k, "supported": _r["owner"]["operator_supported"],
                                    "claims": 0, "namespaces": set()})
        _e["claims"] += 1
        _e["namespaces"].add(_r["namespace"])
inv["operators"]["owning_claims"] = [
    collections.OrderedDict([("kind", e["kind"]), ("supported", e["supported"]), ("claims", e["claims"]),
                             ("namespaces", sorted(e["namespaces"]))]) for e in owning.values()]

# ── 13b. the blobs: raw-enough, redacted data for generating a guide ───────
inv["blobs_schema"] = "tp-pre-blobs/1"
inv["blobs"] = collections.OrderedDict([
    ("argocd-applications", blob_of(R["apps"], app_view, "%s get applications.argoproj.io -A -o json" % K)),
    ("argocd-applicationsets", blob_of(R["appsets"], appset_view, "%s get applicationsets.argoproj.io -A -o json" % K)),
    ("argocd-appprojects", blob_of(R["appprojects"], project_view, "%s get appprojects.argoproj.io -A -o json" % K)),
    ("workloads", collections.OrderedDict([
        ("deployments", blob_of(R["deploy"], workload_view, "%s get deployments.apps -A -o json" % K)),
        ("statefulsets", blob_of(R["sts"], workload_view, "%s get statefulsets.apps -A -o json" % K)),
        ("daemonsets", blob_of(R["ds"], workload_view, "%s get daemonsets.apps -A -o json" % K)),
        ("cronjobs", blob_of(R["cronjob"], workload_view, "%s get cronjobs.batch -A -o json" % K)),
        ("jobs", blob_of(R["job"], workload_view, "%s get jobs.batch -A -o json" % K)),
        ("horizontalpodautoscalers", blob_of(R["hpa"], hpa_view, "%s get horizontalpodautoscalers.autoscaling -A -o json" % K)),
        ("poddisruptionbudgets", blob_of(R["pdb"], pdb_view, "%s get poddisruptionbudgets.policy -A -o json" % K)),
    ])),
])
inv["sections"] = SECTIONS
inv["pvcs"] = rows if R["pvc"].ok else R["pvc"].reason
inv["statefulsets_with_volume_claim_templates"] = sts_rows if R["sts"].ok else R["sts"].reason
inv["engine_data"] = "from TP_DATA_ENGINES in tp-pre.sh"

# ── 14. headline numbers ────────────────────────────────────────────────────
num = lambda v: isinstance(v, (int, float))
unknown_sections = [(n, s) for n, s in SECTIONS.items() if s["status"] == "unknown" and not n.startswith("cr_")]
big = [r for r in LIVE if num(r["requested_bytes"]) and r["requested_bytes"] >= BIG_PVC_BYTES]
many_inodes = [r for r in rows if num(r["inodes_used"]) and r["inodes_used"] >= MANY_FILES]
many_found = [r for r in rows if isinstance(r["file_count"], dict) and r["file_count"]["files"] >= MANY_FILES]
combo = [r for r in LIVE if r["combo_candidate"]]
unk_used = [r for r in rows if not num(r["used_bytes"])]
unk_files = [r for r in rows if not num(r["inodes_used"]) and not isinstance(r["file_count"], dict)]
hot = [n for n in node_rows if num(n.get("requests_cpu_pct")) and (n["requests_cpu_pct"] >= WARN_PCT or (num(n.get("requests_memory_pct")) and n["requests_memory_pct"] >= WARN_PCT))]
over = [n for n in node_rows if num(n.get("requests_cpu_pct")) and (n["requests_cpu_pct"] >= OVER_PCT or (num(n.get("requests_memory_pct")) and n["requests_memory_pct"] >= OVER_PCT))]
NODES_WHY = None if R["nodes"].ok and R["pods"].ok else (R["nodes"].reason or R["pods"].reason)
ks = next((p for p in perms if p["check"].startswith("get namespaces/kube-system")), {})
kube_system_ok = bool(ksuid)
a_kinds = collections.Counter(k for a in argo_apps for k in set(a["source_kinds"]))
# A counter that depends on a read that did not happen is never a number: it
# says what was not read.
def unread_of(*names):
    for n in names:
        if R[n].status == "unknown":
            return R[n].reason
    return None


def counted(value, *whys):
    return next((w for w in whys if w), value)


PVC_WHY = unread_of("pvc") or (None if R["pvc"].ok else R["pvc"].reason)
COPY_WHY = PVC_WHY or unread_of(*WORKLOAD_READS)
_h = holder_unread()
IDLE_WHY = PVC_WHY or unread_of("pods") or ("unknown: %s" % _h if _h else None)   # a count needs every namer read
SMB_WHY = PVC_WHY or unread_of("pv", "sc")
STATS_SHORT = None
if rows and not (node_names and len(STATS) == len(MOUNTING)):
    STATS_SHORT = STATS_WHY or ("unknown: %d of %d nodes with mounted claims gave statistics" % (len(STATS), len(MOUNTING))
                                if node_names else (R["nodes"].reason or "unknown: no node statistics"))
FIND_WHY = None
if rows and not COUNT_FILES:
    FIND_WHY = "unknown: files were not counted, --count-files counts them through pods/exec"
else:
    _failed = [r for r in rows if isinstance(r["file_count"], str) and r["volume_mode"] != "Block"
               and "no running pod" not in r["file_count"]]
    if _failed:
        FIND_WHY = "unknown: %d claim(s) could not be counted (%s), %d counted have over 1 M files" % (
            len(_failed), _failed[0]["file_count"].replace("unknown: ", ""), len(many_found))
RISK_INODES = counted(len(many_inodes), PVC_WHY, STATS_SHORT)
RISK_FIND = counted(len(many_found), PVC_WHY, FIND_WHY)
RISK_COMBO = counted(len(combo), PVC_WHY, unread_of("pods"))
RISK_SMB = counted(len(smb_rows), SMB_WHY)

inv["risks"] = collections.OrderedDict([
    ("pvcs", len(rows) if R["pvc"].ok else R["pvc"].reason),
    ("pvcs_requested_over_1_tib", len(big) if R["pvc"].ok else R["pvc"].reason),
    ("pvcs_used_unknown", len(unk_used) if R["pvc"].ok else R["pvc"].reason),
    ("copies_not_counted", counted(len(COPIES), COPY_WHY)),
    ("own_volumes_not_counted", counted(sum(1 for r in rows if r["product_own"]), PVC_WHY)),
    ("claims_serving_other_claims", counted(sum(1 for r in rows if r["serves_claims"]),
                                            PVC_WHY, unread_of("pods", "services", "pv"))),
    ("pvcs_not_in_use", counted(sum(1 for r in LIVE if r["explanation"]["not_in_use"]), IDLE_WHY)),
    ("pvcs_over_1m_files_by_kubelet_inodes", RISK_INODES),
    ("pvcs_over_1m_files_by_find", RISK_FIND),
    ("pvcs_file_count_unknown", counted(len(unk_files), PVC_WHY)),
    ("pvcs_combo_candidates", RISK_COMBO),
    ("pvcs_smb", RISK_SMB),
    ("nodes_over_70_pct_requests", len(hot) if NODES_WHY is None else NODES_WHY),
    ("nodes_over_80_pct_requests", len(over) if NODES_WHY is None else NODES_WHY),
    ("kube_system_readable", kube_system_ok),
    ("sections_unknown", len(unknown_sections)),
])

# ── 14b. no label value leaves under a key that is not known ────────────────
# Labels, selectors, node selectors, affinity, tolerations and spread
# constraints carry the customer's own words. One pass over the WHOLE document,
# so no view can be forgotten. The same exact keys as the CSV keep their value.
LABEL_KEEP = frozenset((
    "app", "app.kubernetes.io/name", "app.kubernetes.io/instance", "app.kubernetes.io/component",
    "app.kubernetes.io/part-of", "app.kubernetes.io/managed-by", "app.kubernetes.io/version", "helm.sh/chart",
    "trident-port.io/role", "trident-port.io/root-claim", "kubernetes.io/hostname", "kubernetes.io/os",
    "kubernetes.io/arch"))
OMITTED = "<omitted>"
LABEL_MAPS = ("labels", "matchLabels", "nodeSelector", "commonLabels")


def label_map(d):
    return collections.OrderedDict((k, v if k in LABEL_KEEP else OMITTED) for k, v in d.items())


def strip_labels(node):
    """In place: a copy of the whole document doubled the memory of a large
    cluster."""
    if isinstance(node, dict):
        # {key, operator, values} of a selector or an affinity term, and
        # {key, value, effect} of a toleration.
        if "key" in node and ("values" in node or "value" in node or "operator" in node) and node["key"] not in LABEL_KEEP:
            if "values" in node:
                node["values"] = [OMITTED for _ in node["values"] or []]
            if "value" in node:
                node["value"] = OMITTED
        for k, v in node.items():
            if k in LABEL_MAPS and isinstance(v, dict) and not (k == "nodeSelector" and "nodeSelectorTerms" in v):
                node[k] = label_map(v)
            elif k == "selector" and isinstance(v, str):
                node[k] = OMITTED
            elif k == "selector" and isinstance(v, dict) and v and all(isinstance(x, str) for x in v.values()):
                node[k] = label_map(v)
            else:
                strip_labels(v)
    elif isinstance(node, list):
        for x in node:
            strip_labels(x)


strip_labels(inv)
written = masked_inventory(inv)
json.dump(written, open(OUT_JSON, "w"), indent=1, default=str)
# The summary counts with the values as they are and shows these.
AS_WRITTEN = dict(((r["namespace"], r["name"]), r) for r in written["pvcs"]) if isinstance(written["pvcs"], list) else {}


def as_written(r):
    return AS_WRITTEN.get((r["namespace"], r["name"]), r)


# ── 15. the summary a person reads ──────────────────────────────────────────
def why_no_count(claims):
    groups = collections.Counter()
    for r in claims:
        fc = r["file_count"] if isinstance(r["file_count"], str) else ""
        if r["volume_mode"] == "Block":
            groups["raw block, no files"] += 1
        elif "pods could not be read" in fc:
            groups["unknown, the pods could not be read"] += 1
        elif "no running pod" in fc:
            groups["no running pod mounts them"] += 1
        elif "pods/exec" in fc or "exec failed" in fc:
            groups["pods/exec not permitted or failed"] += 1
        elif "not measured" in fc:
            groups["not measured, --count-files measures them"] += 1
        else:
            groups["other, see file_count"] += 1
    return ", ".join("%d %s" % (v, k) for k, v in groups.most_common())



md = []
add = md.append
add("# Trident Port pre-engagement summary — %s" % (CTX or "cluster"))
add("")
add("Generated %s by `tp-pre.sh` (read-only). Raw data: `%s`. Every figure below is read from the cluster; "
    "`unknown:` means the cluster did not say, never zero." % (inv["generated"], os.path.basename(OUT_JSON)))
add("")
add("## Risks first")
add("")
risks = []
if not R["pvc"].ok:
    risks.append("**Claims could not be read**: %s" % R["pvc"].reason)
else:
    risks.append("%d PVC > 1 TiB provisioned" % len(big))
    for r in rows:
        if r["serves_claims"] and not r["product_own"]:
            risks.append("**%s/%s serves %d other claim(s): stopping it stops them**, move those claims first: %s" % (
                r["namespace"], r["name"], len(r["serves_claims"]), first_ten(r["serves_claims"])))
    if unread_of("pods", "services", "pv"):
        risks.append("Whether a claim serves other claims: %s" % unread_of("pods", "services", "pv"))
    if COPIES:
        risks.append("%d copies of this product or of backup tools (%s provisioned) are listed apart and not counted" % (
            len(COPIES), human(sum(r["requested_bytes"] for r in COPIES if num(r["requested_bytes"])))))
    _union = len(set(map(id, many_inodes)) | set(map(id, many_found)))
    risks.append("%s PVC with more than 1 M files (kubelet inodes: %s; find: %s)%s" % (
        _union if _union or (isinstance(RISK_INODES, int) or isinstance(RISK_FIND, int)) else "unknown",
        RISK_INODES, RISK_FIND,
        "; file count unknown for %d claim(s): %s" % (len(unk_files), why_no_count(unk_files)) if unk_files else ""))
    risks.append("%s PVC candidates for block mode (Combo) -- live-sync may not keep up (heuristic: image, operator, size, not measured)" % RISK_COMBO)
    if smb_rows or SMB_WHY:
        risks.append("%s SMB/CIFS claim(s) -- another route" % RISK_SMB)
    if IDLE_WHY:
        risks.append("Claims not in use now: %s" % IDLE_WHY)
    if COPY_WHY:
        risks.append("Copies of earlier runs: %s, so none is left out of the totals" % COPY_WHY)
if not kube_system_ok:
    risks.append("**No access to kube-system**: %s -- the licence fingerprint cannot be read" % inv["license"]["kube_system_uid"])
if R["apps"].ok:
    risks.append("Argo: %d Applications (%s), %s ApplicationSet, %d app-of-apps, %d automated, %d selfHeal, %d with cascade-delete finalizer" % (
        len(argo_apps), ", ".join("%d %s" % (v, k) for k, v in sorted(a_kinds.items())) or "none",
        len(argo_sets) if R["appsets"].status != "unknown" else "unknown (not read)", sum(1 for a in argo_apps if a["is_app_of_apps"]),
        sum(1 for a in argo_apps if a["sync_policy"]["automated"]), sum(1 for a in argo_apps if a["sync_policy"]["self_heal"]),
        sum(1 for a in argo_apps if a["cascade_delete_finalizer"])))
else:
    risks.append("Argo: %s" % R["apps"].say("not installed"))
if R["fx_ks"].ok or R["fx_hr"].ok:
    risks.append("Flux: %s Kustomizations, %s HelmReleases" % tuple(
        len(found) if R[read].status != "unknown" else "unknown (not read)"
        for found, read in ((fx_ks, "fx_ks"), (fx_hr, "fx_hr"))))
if R["sts"].ok:
    risks.append("%d StatefulSet(s) with volumeClaimTemplates (%s)" % (len(sts_rows), ", ".join(
        "%d %s" % (v, k) for k, v in collections.Counter(s["managed_by"].split(":")[0].split(" ")[0] for s in sts_rows).items()) or "none"))
if isinstance(inv["operators"]["unsupported_owning_claims"], list) and inv["operators"]["unsupported_owning_claims"]:
    risks.append("Operators not supported that own claims: " + ", ".join(
        "%s (%d claims)" % (u["kind"], u["claims"]) for u in inv["operators"]["unsupported_owning_claims"]))
if NODES_WHY:
    risks.append("Node capacity: %s" % (NODES_WHY if NODES_WHY.startswith("unknown") else "unknown: " + NODES_WHY))
elif over or hot:
    risks.append("Node capacity: %d node(s) at or above 80%% and %d at or above 70%% of allocatable (requests)" % (len(over), len(hot)))
if is_os and R["scc"].ok and "anyuid" not in sccs:
    risks.append("OpenShift: SCC anyuid is not available")
if unknown_sections:
    risks.append("%d of %d sections came back unknown (reason per section in the table at the end): %s" % (
        len(unknown_sections), len(SECTIONS), ", ".join(n for n, _ in unknown_sections[:24])
        + (", ..." if len(unknown_sections) > 24 else "")))
_loose_rows = [r for r in rows if not owner_known(r)]
if CR_UNREAD and _loose_rows:
    risks.append("%d custom resource type(s) not read, unknown whether one of them names a claim: it matters for the "
                 "%d claim(s) nothing else explains. --print-clusterrole grants them" % (len(CR_UNREAD), len(_loose_rows)))
# A count or a list of claims, applications or operators built while a read
# they come from failed may be short or wrong, and says so.
_why = not_read("who", "git")
if _why:
    risks[:] = [r if "unknown" in r or not re.search(r"candidates|StatefulSet|rphan|perator|pplication|Argo|Flux|serves", r)
                else "%s (%s)" % (r, _why) for r in risks]
for r_ in risks:
    add("- " + r_)
add("")
IF_STARTED = sorted((r for r in rows if r["explanation"]["named_by"]), key=lambda x: (x["namespace"], x["name"]))
if IF_STARTED:
    add("## Not in use now, and named")
    add("")
    _h = holder_unread()
    add("%d claim(s)%s." % (len(IF_STARTED), ", unknown how many more: %s" % _h if _h else ""))
    add("")
    add("If one is started before the migration, it needs a window. That stop is not in any total.")
    add("")
    add("| Claim | Provisioned | Named by |\n|---|---|---|")
    for r in IF_STARTED[:200]:
        size = r["capacity_bytes"] if num(r["capacity_bytes"]) else r["requested_bytes"]
        add("| %s/%s | %s | %s |" % (r["namespace"], r["name"], human(size) if num(size) else "unknown",
                                     r["explanation"]["named_by"]))
    if len(IF_STARTED) > 200:
        add("")
        add("(%d more. Every claim is a row of %s)" % (len(IF_STARTED) - 200, OUT_CSV or OUT_JSON))
    add("")
IN_TEXT = sorted((r for r in rows if r["explanation"]["in_text"]), key=lambda x: (x["namespace"], x["name"]))
if IN_TEXT:
    add("## Not in use now, name found in a text or a status")
    add("")
    add("%d claim(s). Check whether it means the claim. If it does and it is started before the migration, it "
        "needs a window. That stop is not in any total." % len(IN_TEXT))
    add("")
    add("| Claim | Provisioned | Found in |\n|---|---|---|")
    for r in IN_TEXT[:200]:
        size = r["capacity_bytes"] if num(r["capacity_bytes"]) else r["requested_bytes"]
        add("| %s/%s | %s | %s |" % (r["namespace"], r["name"], human(size) if num(size) else "unknown",
                                     r["explanation"]["in_text"]))
    if len(IN_TEXT) > 200:
        add("")
        add("(%d more. Every claim is a row of %s)" % (len(IN_TEXT) - 200, OUT_CSV or OUT_JSON))
    add("")
add("## Cluster")
add("")
add("| Item | Value |\n|---|---|")
add("| kube-system UID (licence fingerprint) | `%s` |" % inv["license"]["kube_system_uid"])
if inv["license"].get("openshift_cluster_id"):
    add("| OpenShift clusterID | `%s` |" % inv["license"]["openshift_cluster_id"])
add("| Kubernetes | %s |" % inv["platform"]["kubernetes_version"])
add("| Platform | %s %s |" % (inv["platform"]["platform"], inv["platform"]["openshift_version"] if inv["platform"]["platform"] == "openshift" else ""))
add("| SCC anyuid / hostmount-anyuid / privileged | %s / %s / %s |" % (inv["platform"]["scc_anyuid"], inv["platform"]["scc_hostmount_anyuid"], inv["platform"]["scc_privileged"]))
add("| Trident | %s |" % (inv["trident"]["version"] if inv["trident"]["installed"] is True else
                          ("not installed" if inv["trident"]["installed"] is False else inv["trident"]["installed"])))
add("| Darksite | %s |" % darksite)
add("")
add("## Claims")
add("")
if R["pvc"].ok:
    tot_req = sum(r["requested_bytes"] for r in LIVE if num(r["requested_bytes"]))
    _own = sum(1 for r in rows if r["product_own"])
    add("%d claims, %s provisioned%s%s." % (len(LIVE), human(tot_req), ", plus %d copies not counted" % len(COPIES) if COPIES else "",
                                         ", plus %d of Trident Port itself, not migrated" % _own if _own else ""))
    add("")
    add("Occupied is what the kubelet reports after storage efficiency: the copy may move more. It sizes nothing.")
    add("")
    add("| Claim | Provisioned | Occupied (info) | Files (inodes) | Class | Mode | Held by | Combo |\n|---|---|---|---|---|---|---|---|")
    ranked = sorted(LIVE, key=lambda r: -(r["requested_bytes"] if num(r["requested_bytes"]) else 0))
    for r in ranked[:40]:
        fc = r["file_count"]["files"] if isinstance(r["file_count"], dict) else r["inodes_used"]
        add("| %s/%s | %s | %s | %s | %s | %s %s | %s | %s |" % (
            r["namespace"], r["name"], human(r["requested_bytes"]), human(r["used_bytes"]) if num(r["used_bytes"]) else "unknown",
            ("at least %s" % fc if isinstance(r["file_count"], dict) and (r["file_count"].get("at_least") or r["file_count"].get("capped"))
             else fc) if num(fc) else "unknown", r["storage_class"], ",".join(ACCESS.get(m, m) for m in r["access_modes"]), r["volume_mode"],
            as_written(r)["workload"],
            "yes" if r["combo_candidate"] else (as_written(r)["combo_candidate"] or "")))
    if len(ranked) > 40:
        add("")
        add("(%d more claims. Every claim is a row of %s)" % (len(ranked) - 40, OUT_CSV or OUT_JSON))
else:
    add(R["pvc"].reason)
add("")
if COPIES:
    add("## Copies left by this product and backup tools: %d" % len(COPIES))
    add("")
    add("Not counted as data to migrate.")
    add("")
    add("| Claim | Provisioned | Tool | Of |\n|---|---|---|---|")
    for r in sorted(COPIES, key=lambda x: (x["namespace"], x["name"]))[:200]:
        add("| %s/%s | %s | %s | %s |" % (r["namespace"], r["name"], human(r["requested_bytes"]), r["copy"]["tool"], r["copy"]["of"]))
    if len(COPIES) > 200:
        add("")
        add("(%d more. Column copyOf of %s)" % (len(COPIES) - 200, OUT_CSV or OUT_JSON))
    add("")
img = inv["images_and_snapshots"]
if any(isinstance(img[k], list) and img[k] for k in ("data_sources", "data_import_crons", "volume_snapshots")):
    add("## Golden images and snapshots")
    add("")
    add("A claim copy does not carry snapshots. Golden images are recreated at the destination.")
    add("")
    for k, label in (("data_sources", "DataSource"), ("data_import_crons", "DataImportCron"), ("volume_snapshots", "VolumeSnapshot")):
        if isinstance(img[k], list):
            for x in img[k][:100]:
                add("- %s %s/%s%s" % (label, x["namespace"], x["name"], " from %s" % x["source"] if x.get("source") else
                                       " of claim %s" % x["source_claim"] if x.get("source_claim") else ""))
            if len(img[k]) > 100:
                add("- (%d more %s in %s)" % (len(img[k]) - 100, label, OUT_JSON))
        else:
            add("- %s: %s" % (label, img[k]))
    add("")
argo_rows = [r for r in rows if r["argo_repo"] != "-"]
if argo_rows:
    add("## Argo CD: where each claim comes from")
    add("")
    add("| Claim | Repository | Path | StorageClass set in |\n|---|---|---|---|")
    for r in argo_rows[:300]:
        add("| %s/%s | %s | %s | %s |" % (r["namespace"], r["name"], r["argo_repo"], r["argo_path"], r["storage_class_set_in"]))
    if len(argo_rows) > 300:
        add("")
        add("(%d more. Columns argoRepo, argoPath, storageClassSetIn of %s)" % (len(argo_rows) - 300, OUT_CSV or OUT_JSON))
    add("")
add("## Applications: %s" % (len(APPLICATIONS) if R["pvc"].ok else R["pvc"].reason))
add("")


def shown(v):
    return ", ".join(str(x) for x in v) if isinstance(v, list) else str(v)


for a in sorted(APPLICATIONS, key=lambda x: (x["namespace"], x["name"]))[:200]:
    add("### %s/%s (%s)" % (a["namespace"], a["name"], a["type"]))
    add("")
    add("- claims: %d, %s provisioned, class %s" % (len(a["claims"]), human(a["provisioned_bytes"]), shown(a["storage_classes"])))
    add("- StorageClass set in: %s" % shown(a["storage_class_set_in"]))
    if a["replicas"] is not None:
        add("- replicas: %s%s%s" % (a["replicas"], ", %d ready" % a["pods_ready"] if a["pods_ready"] is not None
                                    else (", ready unknown (pods not read)" if R["pods"].status == "unknown" else ""),
                                    ", primary %s" % a["leader"] if a["leader"] else ""))
    for k, label in (("placement", "placement"), ("pod_disruption_budgets", "PodDisruptionBudget"), ("autoscalers", "autoscaler"),
                     ("exposed_by", "exposed by"), ("depends_on", "depends on"), ("scheduled_backups", "scheduled backups")):
        if a[k]:
            add("- %s: %s" % (label, shown(a[k])))
    if isinstance(a["services"], list) and a["services"]:
        add("- services: %s" % ", ".join("%s:%s" % (x["name"], "/".join(str(p_) for p_ in x["ports"])) for x in a["services"]))
    elif isinstance(a["services"], str):
        add("- services: %s" % a["services"])
    if a["replication_facts"]:
        add("- replication: %s" % ", ".join("%s=%s" % kv for kv in list(a["replication_facts"].items())[:12]))
    if a["volume_snapshots"]:
        add("- existing snapshots: %d, they do not travel" % a["volume_snapshots"])
    add("")
if len(APPLICATIONS) > 200:
    add("(%d more applications in %s, key applications)" % (len(APPLICATIONS) - 200, OUT_JSON))
    add("")
add("## Questions the cluster does not answer")
add("")
for q in QUESTIONS:
    if not q["count"]:
        add("- %s" % q["question"])
        continue
    add("- %s (%d: %s%s)" % (q["question"], q["count"], ", ".join(q["about"][:6]), ", ..." if q["count"] > 6 else ""))
if not QUESTIONS:
    add("none")
add("")
flux_rows = [r for r in rows if r["owner"]["gitops"].startswith("flux-")]
if flux_rows:
    add("## Flux: where each claim comes from")
    add("")
    add("| Claim | Managed by | Repository | Path or chart | StorageClass set in |\n|---|---|---|---|---|")
    for r in flux_rows[:300]:
        v = as_written(r)
        add("| %s/%s | %s | %s | %s | %s |" % (r["namespace"], r["name"], v["owner"]["gitops"], v["git_repo"],
                                              v["git_path"], v["storage_class_set_in"]))
    if len(flux_rows) > 300:
        add("")
        add("(%d more. Columns gitRepo, gitPath, storageClassSetIn of %s)" % (len(flux_rows) - 300, OUT_CSV or OUT_JSON))
    add("")
add("## Who manages each claim")
add("")
add("Read from the pods, workloads, Applications and ClusterServiceVersions the collector already lists "
    "(nothing more is read). `unknown:` is a read that failed or an owner that cannot be followed, "
    "never `none`. `route` comes from the product's operator list and the kind of workload; it is what "
    "Trident Port would try, not a measurement of the migration.")
add("")
if R["pvc"].ok and rows:
    platform_rows = [r for r in rows if r["owner"]["platform"] == "yes"]
    other_rows = [r for r in rows if r["owner"]["platform"] != "yes"]
    for title, group in (("Platform claims (openshift-*, kube-*, kube-system and the other namespaces the product hides as platform) — listed, never hidden", platform_rows),
                         ("All other claims", other_rows)):
        add("### %s: %d" % (title, len(group)))
        add("")
        if not group:
            add("none")
            add("")
            continue
        add("| Claim | Storage class | Operator (kind/name) | Supported | OLM | GitOps | Helm release | Route |")
        add("|---|---|---|---|---|---|---|---|")
        for r in sorted(group, key=lambda x: (x["namespace"], x["name"])):
            o = as_written(r)["owner"]
            add("| %s/%s | %s | %s | %s | %s | %s | %s | %s |" % (
                r["namespace"], r["name"], r["storage_class"], o["operator"], o["operator_supported"],
                o["olm_csv"], o["gitops"], o["helm_release"], o["route"]))
        add("")
    long_names = [r for r in rows if r["owner"]["destination_name_note"] != "-"]
    if long_names:
        add("### Destination names over %d characters: %d" % (MAX_LABEL, len(long_names)))
        add("")
        for r in long_names:
            add("- %s/%s: %s" % (r["namespace"], r["name"], r["owner"]["destination_name_note"]))
        add("")
    unknown_owner = [r for r in rows if r["owner"]["operator"].startswith("unknown")]
    if unknown_owner:
        add("%d claim(s) have an unknown operator; the reason is in the `operator` column." % len(unknown_owner))
        add("")
else:
    add(R["pvc"].reason)
    add("")
add("## What each claim is")
add("")
if R["pvc"].ok:
    states = collections.Counter("not in use now; name found in a text or a status" if r["explanation"]["in_text"]
                                 else r["explanation"]["state"].split(":")[0].split(" named by ")[0].split(". ")[0] for r in rows)
    add(", ".join("%d %s" % (v, k) for k, v in states.most_common()) or "no claims")
    add("")
    other = [r for r in rows if r["explanation"]["state"] != "mounted"]
    if other:
        add("| Claim | State | Created by | Controlled by | Certainty |\n|---|---|---|---|---|")
        for r in sorted(other, key=lambda x: (x["namespace"], x["name"]))[:200]:
            e = as_written(r)["explanation"]
            add("| %s/%s | %s | %s | %s | %s |" % (r["namespace"], r["name"], e["state"], e["created_by"], e["chain_text"], e["certainty"]))
        if len(other) > 200:
            add("")
            add("(%d more. Every claim is a row of %s)" % (len(other) - 200, OUT_CSV or OUT_JSON))
        add("")
    unknown_ops = collections.OrderedDict()
    for r in rows:
        d = r["explanation"]["operator_detail"]
        if d and not d["supported"]:
            unknown_ops.setdefault((d["kind"], d["group"]), [d, 0])[1] += 1
    if unknown_ops:
        add("### Operators outside the product list")
        add("")
        add("| Kind | Group | CRD | Example resource | Controller | Version | Claims |\n|---|---|---|---|---|---|---|")
        for (kind, grp), (d, n) in unknown_ops.items():
            add("| %s | %s | %s | %s | %s/%s (%s) | %s | %d |" % (
                kind, grp, d["crd"], d["cr"], d["controller"]["namespace"] or "-", d["controller"]["deployment"],
                d["controller"]["certainty"], d["operator_version"], n))
        add("")
else:
    add(R["pvc"].reason)
    add("")
add("## Operators")
add("")
if isinstance(inv["operators"]["supported_present"], list):
    for o in inv["operators"]["supported_present"]:
        add("- %s (%s): %s custom resource(s); operator %s%s" % (
            o["kind"], o["crd"], o["custom_resources"], o["operator_version"], "; CRD refuses zero replicas" if o["refuses_zero"] else ""))
    if not inv["operators"]["supported_present"]:
        add("- no supported operator CRD present")
else:
    add("- not read: %s (operator presence, custom resource counts and versions are unknown)" % inv["operators"]["supported_present"])
if inv["operators"]["owning_claims"]:
    add("")
    add("Operators that own claims in the table above (same owners, same support verdict):")
    for o in inv["operators"]["owning_claims"]:
        add("- %s: %d claim(s) in %s; supported by Trident Port: %s" % (
            o["kind"], o["claims"], ", ".join(o["namespaces"]), o["supported"]))
add("")
add("## Where each section came from")
add("")
add("| Section | Status | Origin |\n|---|---|---|")
for n, s in SECTIONS.items():
    add("| %s | %s | `%s` |" % (n, s.get("reason") or s["status"], s["origin"]))
add("")
# The same for the cards, the questions and the state counts of the summary.
# column of a table that holds a conclusion: from which one, per section
TABLE_FROM = {"## Claims": 6, "## Argo CD": 1, "## Flux": 1, "## Who manages each claim": 2, "## What each claim is": 1}
_why = not_read("who", "git")
_from, _head = None, True
for i_, line_ in enumerate(md):
    if line_.startswith("## "):
        _from = next((v for k, v in TABLE_FROM.items() if line_.startswith(k)), None)
    if not line_.startswith("|"):
        _head = True
        continue
    if _head or set(line_) <= set("|- "):
        _head = False
        continue
    if _from is not None:
        LOOSE[0] = next((needs_custom(r) for r in rows
                         if line_.startswith("| %s/%s |" % (r["namespace"], r["name"]))), None)
        _why = not_read("who", "git")
        LOOSE[0] = None
    if _why and _from is not None:
        cells_ = [c.strip() for c in line_.strip().strip("|").split("|")]
        owned_ = line_.startswith("| ") and _from == 2 and len(cells_) > 3 and "/" in cells_[2] \
            and not cells_[2].startswith("unknown")
        md[i_] = "| %s |" % " | ".join(
            c if n < _from or c.startswith("unknown") or (owned_ and n in (2, 3)) else "%s (%s)" % (c, _why)
            for n, c in enumerate(cells_))
BUILT_FROM = {"## Applications": ("who", "git", "services"), "## Questions": ("who", "git", "services"),
              "## Operators": ("who", "olm"), "## What each claim is": ("who", "git")}
_section = None
for i_, line_ in enumerate(md):
    if line_.startswith("## "):
        _section = next((v for k, v in BUILT_FROM.items() if line_.startswith(k)), None)
    why_ = not_read(*_section) if _section else None
    counts_ = re.match(r"^\d+ [a-z]", line_)
    if why_ and "unknown" not in line_ and (line_.startswith(("- ", "### ", "## Applications: ")) or counts_):
        md[i_] = "%s (%s)" % (line_, why_)
open(OUT_MD, "w").write("\n".join(md) + "\n")

say("   inventory:  %s" % OUT_JSON)
say("   summary:    %s" % OUT_MD)
if R["pvc"].ok:
    _plat = [r for r in rows if r["owner"]["platform"] == "yes"]
    say("   claims listed: %d, of which %d in platform namespaces (listed with their route, not hidden)" % (len(rows), len(_plat)))
    say("   operator unknown for %d claim(s); destination name over %d characters for %d" % (
        len([r for r in rows if r["owner"]["operator"].startswith("unknown")]), MAX_LABEL,
        len([r for r in rows if r["owner"]["destination_name_note"] != "-"])))
for r_ in risks[:14]:
    say("   * " + r_.replace("**", ""))
if R["pvc"].ok:
    for r in rows:
        if r["serves_claims"] and not r["product_own"]:
            say("   %s/%s serves other claims: %s" % (r["namespace"], r["name"], first_ten(r["serves_claims"])))
TP_INV_PY
}

sec "G2. FULL INVENTORY — for planning a bulk migration"
INV_JSON="tp-pre-${CTX}-${STAMP}.json"
INV_MD="tp-pre-${CTX}-${STAMP}.md"
TGZ="tp-pre-${CTX}-${STAMP}.tgz"
if command -v python3 >/dev/null 2>&1; then
  tp_inventory || { TP_INV_RC=$?
    echo "   *** the inventory step failed (rc=$TP_INV_RC): send the files that exist anyway ***"; }
else
  echo "   unknown: python3 is not installed here, so the machine-readable inventory"
  echo "   and the summary were not produced. Everything above is still valid."
fi

# ============================================================================
# tp_block_mirror_probe <namespace> <pod> <container>
#
# WHAT THIS ANSWERS, AND WHY IT IS SAFE TO ASK FROM HERE.
#
# Whether this cluster's nodes can run a HOT block-cutover — the application
# keeps writing to its existing block claim while the data mirrors across, and
# the cutover itself is a sub-second pause rather than a copy window — depends
# on an in-kernel device-mapper engine being available on the node. Until this
# was asked, that was a fact nobody in a pre-assessment ever went and got: not
# because it is hard, but because nothing here needed to touch a customer's
# node before.
#
# It can be answered WITHOUT creating anything new. Trident's own node
# plugin — the DaemonSet the customer already has running, a prerequisite of
# using Trident CSI at all — is `privileged: true` and mounts the host's
# `/sys` straight into the container, plus the ENTIRE host root at `/host`
# (bidirectional). A `kubectl exec` into that ALREADY-RUNNING pod, reading
# `/sys/module/<name>` (loaded right now) and `chroot /host modinfo <name>`
# (present in the kernel's own module tree, whether loaded or not) is exactly
# the same class of read section F already performs against
# `deploy/trident-controller` with `tridentctl get backend` a few hundred
# lines above — nothing here is created, patched, scaled or deleted.
#
# BOTH CHECKS, NOT JUST ONE. These modules commonly auto-load only at the
# first `dmsetup create`, so `/sys/module` alone would report "not available"
# on a node where the capability plainly exists and simply has not been used
# yet. `modinfo` against the host's own module tree under `/host` answers the
# question an `insmod` would, without running one.
#
# THE ENGINE'S NAME NEVER REACHES A CUSTOMER'S DISK. Which concrete module
# this finds is Trident Port's own operating detail, kept out of the public
# report by decision — see the header of section H below, and the block
# comment over the INTERNAL section at the end of this file, which is the
# only place this function's raw output is ever printed, and only to a
# terminal fd, never to $OUT or $CSV.
# tp_exec_sh <ns> <pod> <container> <script>
# `exec ... sh -c`, with one addition: rc 127 when the container HAS NO SHELL
# (Trident's `trident-main` has none on OpenShift / 26.06, measured), so the
# caller can tell "no shell" apart from "the read failed".
tp_exec_sh() {
  _e=$(mktemp 2>/dev/null) || _e=/dev/null
  rm -f "${TP_RD:-/tmp}/tp-exec-why.${TP_RUN:-$$}"
  $K exec -n "$1" "$2" -c "$3" -- sh -c "$4" 2>"$_e"
  _rc=$?
  if [ "$_rc" -ne 0 ] && grep -qiE "executable file.*not found" "$_e" 2>/dev/null; then
    [ "$_e" = /dev/null ] || rm -f "$_e"; return 127
  fi
  # The real reason (forbidden, timeout...) is kept for the caller: the probe
  # runs inside a command substitution and cannot hand it back otherwise.
  [ "$_rc" -ne 0 ] && [ "$_e" != /dev/null ] && tp_why_of "$_e" "$_rc" > "${TP_RD:-/tmp}/tp-exec-why.${TP_RUN:-$$}"
  [ "$_e" = /dev/null ] || rm -f "$_e"; return "$_rc"
}
# The reason the last exec failed, or nothing.
tp_exec_why() { head -n 1 "${TP_RD:-/tmp}/tp-exec-why.${TP_RUN:-$$}" 2>/dev/null; }

# tp_exec_cat <ns> <pod> <container> <path>
# Reads one file with no shell. Prints it. rc 0 read, 2 file absent, 3 the
# container has no `cat` either (or anything else went wrong).
tp_exec_cat() {
  _e=$(mktemp 2>/dev/null) || _e=/dev/null
  $K exec -n "$1" "$2" -c "$3" -- cat "$4" 2>"$_e"
  _rc=$?
  if [ "$_rc" -eq 0 ]; then _r=0
  elif grep -qi "no such file" "$_e" 2>/dev/null; then _r=2
  else _r=3; fi
  [ "$_e" = /dev/null ] || rm -f "$_e"
  return "$_r"
}

tp_block_mirror_probe() {
  _ns=$1; _pod=$2; _c=$3; _node=${4:-}
  # What the one exec per node already brought, and its failure text.
  _pf="${TP_RD:-/tmp}/probe/$_pod"
  if [ -f "$_pf.h" ]; then
    rm -f "${TP_RD:-/tmp}/tp-exec-why.${TP_RUN:-$$}"
    [ -f "$_pf.why" ] && cp "$_pf.why" "${TP_RD:-/tmp}/tp-exec-why.${TP_RUN:-$$}"
    cat "$_pf.h"; return 0
  fi
  _out=$(tp_exec_sh "$_ns" "$_pod" "$_c" '
    for m in dm_raid dm_mirror; do
      loaded=no
      [ -d "/sys/module/$m" ] && loaded=yes
      present=unknown
      if command -v chroot >/dev/null 2>&1; then
        hyphenated=$(printf "%s" "$m" | tr "_" "-")
        if chroot /host modinfo "$hyphenated" >/dev/null 2>&1; then
          present=yes
        else
          present=no
        fi
      fi
      printf "%s loaded=%s present=%s\n" "$m" "$loaded" "$present"
    done
  ')
  _rc=$?
  if [ "$_rc" -ne 127 ]; then printf '%s\n' "$_out" | sed '/^$/d'; return 0; fi
  # No shell. /proc/modules is the host kernel's list from any container.
  # It says what is LOADED; absence is never reported as "not available"
  # (present=unknown), because a module may load on first use.
  _mods=$(tp_exec_cat "$_ns" "$_pod" "$_c" /proc/modules)
  if [ $? -eq 0 ] && [ -n "$_mods" ]; then
    for _m in dm_raid dm_mirror; do
      if printf '%s\n' "$_mods" | awk -v m="$_m" '$1==m{f=1} END{exit !f}'; then
        printf '%s loaded=yes present=unknown\n' "$_m"
      else
        printf '%s loaded=no present=unknown\n' "$_m"
      fi
    done
    return 0
  fi
  # Last resort, only when asked: a temporary privileged pod on the node.
  if [ "${TP_NODE_DEBUG:-false}" = true ] && [ "${TP_CLI:-$K}" = oc ] && [ -n "$_node" ]; then
    _out=$(timeout 90 oc debug "node/$_node" --quiet -- chroot /host sh -c '
      for m in dm_raid dm_mirror; do
        loaded=no; [ -d "/sys/module/$m" ] && loaded=yes
        present=unknown
        said=$(modinfo "$(printf "%s" "$m" | tr _ -)" 2>&1) && present=yes || case "$said" in *[Mm]odule*"not found"*) present=no ;; esac
        printf "%s loaded=%s present=%s\n" "$m" "$loaded" "$present"
      done' 2>/dev/null)
    if [ -n "$_out" ]; then printf '%s\n' "$_out"; return 0; fi
  fi
  echo "nosh=unreadable"
}

# ============================================================================
sec "H. HOT BLOCK-CUTOVER — can this cluster's nodes run it"

echo "-- Live block migration, without moving a single block yet --"
echo "   A block claim can always migrate OFFLINE: stop the application, copy"
echo "   the device, start it on the new claim. Some engines let it move HOT"
echo "   instead — the application keeps writing to its existing claim while"
echo "   the data mirrors across, and the cutover itself is a brief pause"
echo "   rather than a copy window. Whether that is possible here is a fact"
echo "   about this cluster's own nodes, asked once, before anything is"
echo "   proposed — not a promise made and checked later."
echo "   Read from Trident's OWN node plugin, already running and already"
echo "   privileged: the same kind of read-only exec section F already"
echo "   performs against the controller. Nothing new is created."

TP_H_NS="${TRIDENT_NS:-trident}"
TP_H_PODS=""
if tp_read "the Trident node pods" "$TP_RD/tp-hpods.$TP_RUN" $K get pods -n "$TP_H_NS" -l app=node.csi.trident.netapp.io \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.nodeName}{"\t"}{.status.phase}{"\n"}{end}'; then
  TP_H_PODS=$(cat "$TP_RD/tp-hpods.$TP_RUN")
else
  TP_H_UNREAD=$TP_WHY
  echo "   The nodes were not asked."
fi
rm -f "$TP_RD/tp-hpods.$TP_RUN"

if [ -n "${TP_H_UNREAD:-}" ]; then
  echo "   unknown: the Trident node pods could not be read, so no node was asked."
elif [ -z "$TP_H_PODS" ]; then
  echo "   NOT CHECKED — no Trident node pod found (label"
  echo "   app=node.csi.trident.netapp.io, namespace $TP_H_NS). Either Trident"
  echo "   is not installed here yet, or its node plugin is not up; section A"
  echo "   already says which. Do not read this as 'not available' — nobody"
  echo "   could be asked."
else
  TP_H_RUNNING=$(echo "$TP_H_PODS" | awk -F'\t' '$3 == "Running"')
  TP_H_TOTAL=$(echo "$TP_H_PODS" | grep -c . || echo 0)
  TP_H_RUNNING_N=$(echo "$TP_H_RUNNING" | grep -c . || echo 0)
  TP_H_NOT_RUNNING=$((TP_H_TOTAL - TP_H_RUNNING_N))

  # A cap, not a shortcut taken for free. Querying every node is one
  # kubectl exec per node, and an estate can hold hundreds of them. The
  # kernel modules a node offers follow its OS image, and a node POOL
  # normally shares one image — so a sample answers the common case, and
  # every node past the cap is reported as UNMEASURED, never assumed to
  # match the ones that were.
  TP_H_SAMPLE=$TP_H_RUNNING
  TP_H_MODELS=0
  if [ -n "${TP_NS_FILE:-}" ] && [ "${TP_H_RUNNING_N:-0}" -gt 100 ] && ! ${TP_ALL_NODES:-false}; then
    TP_RD_QUIET=1 tp_read "the node documents (to sample the node models)" "$TP_RD/tp-hnodes.$TP_RUN" $K get nodes -o json
    TP_H_PICK=$(printf '%s\n' "$TP_H_RUNNING" | python3 -I "${TP_NS_FILE:-}" pick "$TP_RD/tp-hnodes.$TP_RUN" false)
    if [ -n "$TP_H_PICK" ]; then
      TP_H_MODELS=$(printf '%s\n' "$TP_H_PICK" | head -1 | cut -f3)
      TP_H_SAMPLE=$(printf '%s\n' "$TP_H_PICK" | tail -n +2)
    fi
  fi
  TP_H_SAMPLE_N=$(echo "$TP_H_SAMPLE" | grep -c . || echo 0)

  [ "${TP_H_NOT_RUNNING:-0}" -gt 0 ] && {
    echo "   $TP_H_NOT_RUNNING node pod(s) are not Running and were skipped —"
    echo "   reported as unmeasured below, never as unavailable."
  }
  [ "${TP_H_RUNNING_N:-0}" -gt "${TP_H_SAMPLE_N:-0}" ] && {
    echo "   $TP_H_SAMPLE_N of $TP_H_RUNNING_N running node(s) were looked at: $TP_H_MODELS node model(s)"
    echo "   (kubelet, kernel, OS, architecture, pool or instance type), up to 3 of each."
    echo "   The others are UNMEASURED, not assumed. --all-nodes looks at every one."
  }
  # One exec per node brings what this section and the next ask, 8 at a time.
  if [ -n "${TP_NS_FILE:-}" ]; then
    printf '%s\n' "$TP_H_SAMPLE" | python3 -I "${TP_NS_FILE:-}" probe "$TP_RD/probe" "$TP_H_NS" trident-main "$TP_NODE_DEBUG"
  fi

  TP_H_YES=0; TP_H_NO=0; TP_H_UNKNOWN=0
  while IFS=$'\t' read -r TP_H_POD TP_H_NODE TP_H_PHASE; do
    [ -n "$TP_H_POD" ] || continue
    TP_H_RAW=$(tp_block_mirror_probe "$TP_H_NS" "$TP_H_POD" trident-main "$TP_H_NODE")
    if [ -z "$TP_H_RAW" ]; then
      TP_H_WHY=$(tp_exec_why)
      if [ -n "$TP_H_WHY" ]; then
        printf '   %-40s UNKNOWN — the node pod could not be read: %s\n' "$TP_H_NODE" "$TP_H_WHY"
        tp_note_unread "the block-mirror probe on node $TP_H_NODE" "$TP_H_WHY"
        TP_H_EXPLAINED=$((${TP_H_EXPLAINED:-0} + 1))
      else
        printf '   %-40s UNKNOWN — the node pod did not answer\n' "$TP_H_NODE"
        tp_note_unread "the block-mirror probe on node $TP_H_NODE" "the node pod did not answer"
      fi
      TP_H_UNKNOWN=$((TP_H_UNKNOWN + 1))
    elif echo "$TP_H_RAW" | grep -q 'nosh=unreadable'; then
      printf '   %-40s UNKNOWN — the node pod has no shell to read with\n' "$TP_H_NODE"
      tp_note_unread "the block-mirror probe on node $TP_H_NODE" "the node pod has no shell"
      TP_H_UNKNOWN=$((TP_H_UNKNOWN + 1))
      TP_H_NEEDS_DEBUG=yes
    elif echo "$TP_H_RAW" | grep -qE 'loaded=yes|present=yes'; then
      printf '   %-40s available\n' "$TP_H_NODE"
      TP_H_YES=$((TP_H_YES + 1))
    elif echo "$TP_H_RAW" | grep -q 'present=unknown'; then
      printf '   %-40s UNKNOWN — not loaded now; the node pod cannot look further\n' "$TP_H_NODE"
      tp_note_unread "the block-mirror probe on node $TP_H_NODE" "not loaded now and the node pod cannot look further"
      TP_H_UNKNOWN=$((TP_H_UNKNOWN + 1))
    else
      printf '   %-40s not available\n' "$TP_H_NODE"
      TP_H_NO=$((TP_H_NO + 1))
    fi
  done <<TP_H_LOOP
$TP_H_SAMPLE
TP_H_LOOP

  echo
  if [ "$TP_H_NO" -gt 0 ]; then
    echo "   *** AT LEAST ONE NODE CANNOT RUN A HOT BLOCK-CUTOVER ***"
    echo "     Block claims scheduled there still migrate — offline, the same"
    echo "     way every block claim migrates today. A hot cutover is not an"
    echo "     option on that node until this is looked at."
  elif [ "$TP_H_YES" -gt 0 ] && [ "$TP_H_UNKNOWN" -eq 0 ]; then
    echo "   every node checked can run a hot block-cutover."
  fi
  [ -n "${TP_H_NEEDS_DEBUG:-}" ] && {
    echo "   The node plugin container has no shell. By hand, per node:"
    echo "     oc debug node/<node> -- chroot /host sh -c 'grep -E \"^(dm_raid|dm_mirror) \" /proc/modules; ls -d /sys/module/dm_raid /sys/module/dm_mirror'"
    if [ "${TP_CLI:-$K}" = oc ]; then
      echo "   Or re-run with --node-debug: it creates a temporary privileged"
      echo "   pod on each node (oc deletes it on exit)."
    fi
  }
  [ "${TP_H_UNKNOWN:-0}" -gt 0 ] && {
    echo "   $TP_H_UNKNOWN node(s) UNKNOWN. Read as 'not checked', never as"
    echo "   'not available'."
    [ "${TP_H_EXPLAINED:-0}" -gt 0 ] && \
      echo "   $TP_H_EXPLAINED of them with the reason the read failed, on the line above."
    [ "${TP_H_UNKNOWN:-0}" -gt "${TP_H_EXPLAINED:-0}" ] && {
      echo "   Where no reason is given the node pod may lack a shell utility this read"
      echo "   needs, which says nothing about the kernel underneath it."
    }
  }
fi

# ============================================================================
# tp_hostnqn_path_probe <namespace> <pod> <container>
#
# hostPID: true on the node plugin means its
# usual /host bind mount never happens, so the hostNQN it looks for under
# /host/etc/nvme/hostnqn is really at /etc/nvme/hostnqn. Upstream Trident bug.
# Read-only exec, same class of read as tp_block_mirror_probe.
tp_hostnqn_path_probe() {
  _ns=$1; _pod=$2; _c=$3
  # What the one exec per node already brought, and its failure text.
  _pf="${TP_RD:-/tmp}/probe/$_pod"
  if [ -f "$_pf.i" ]; then
    rm -f "${TP_RD:-/tmp}/tp-exec-why.${TP_RUN:-$$}"
    [ -f "$_pf.why" ] && cp "$_pf.why" "${TP_RD:-/tmp}/tp-exec-why.${TP_RUN:-$$}"
    cat "$_pf.i"; return 0
  fi
  _out=$(tp_exec_sh "$_ns" "$_pod" "$_c" '
    nvme_dir=no
    [ -d /etc/nvme ] && nvme_dir=yes
    real=no
    [ -f /etc/nvme/hostnqn ] && real=yes
    hostprefixed=no
    [ -f /host/etc/nvme/hostnqn ] && hostprefixed=yes
    printf "nvme_dir=%s real=%s hostprefixed=%s\n" "$nvme_dir" "$real" "$hostprefixed"
  ')
  _rc=$?
  if [ "$_rc" -ne 127 ]; then printf '%s\n' "$_out" | sed '/^$/d'; return 0; fi
  # No shell: read the two files with `cat`. Both absent is ambiguous (no
  # NVMe here, or no hostnqn yet), so it is not answered.
  tp_exec_cat "$_ns" "$_pod" "$_c" /etc/nvme/hostnqn >/dev/null; _r1=$?
  tp_exec_cat "$_ns" "$_pod" "$_c" /host/etc/nvme/hostnqn >/dev/null; _r2=$?
  if [ "$_r1" -eq 3 ] || [ "$_r2" -eq 3 ] || { [ "$_r1" -eq 2 ] && [ "$_r2" -eq 2 ]; }; then
    echo "nosh=unreadable"; return 0
  fi
  _real=no; [ "$_r1" -eq 0 ] && _real=yes
  _hp=no; [ "$_r2" -eq 0 ] && _hp=yes
  echo "nvme_dir=yes real=$_real hostprefixed=$_hp"
}

# ============================================================================
sec "I. HOSTNQN PATH CONVENTION"

echo "-- Whether Trident can find this node's hostNQN, before anything is built --"
echo "   Trident's node plugin reads NVMe-TCP's hostNQN from a path prefixed"
echo "   with /host, assuming a bind mount of the host root into its own"
echo "   container. hostPID: true on that plugin means the bind mount never"
echo "   happens. Upstream Trident bug, not fixed here — this only says the"
echo "   RISK CONDITION is present, before Trident provisions anything over"
echo "   NVMe-TCP. Definitive answer, once deployed: TridentNode.spec.nqn,"
echo "   which tp plan already reads and warns on when empty."

if [ -n "${TP_H_UNREAD:-}" ]; then
  echo "   unknown: the Trident node pods could not be read, so no node was asked."
elif [ -z "${TP_H_PODS:-}" ]; then
  echo "   NOT CHECKED — no Trident node pod found (section H already said"
  echo "   why). Nobody could be asked."
else
  TP_I_FLAGGED=0; TP_I_UNKNOWN=0
  while IFS=$'\t' read -r TP_I_POD TP_I_NODE TP_I_PHASE; do
    [ -n "$TP_I_POD" ] || continue
    TP_I_HOSTPID=$($K get pod "$TP_I_POD" -n "$TP_H_NS" -o jsonpath='{.spec.hostPID}' 2>/dev/null)
    TP_I_RC=$?
    if [ "$TP_I_RC" -ne 0 ]; then
      printf "   %-40s UNKNOWN -- could not read this pod's own spec\n" "$TP_I_NODE"
      tp_note_unread "the spec of the node pod on $TP_I_NODE" "the read failed"
      TP_I_UNKNOWN=$((TP_I_UNKNOWN + 1))
    elif [ "$TP_I_HOSTPID" != "true" ]; then
      printf "   %-40s hostPID: false -- the /host convention applies normally here\n" "$TP_I_NODE"
    else
      TP_I_RAW=$(tp_hostnqn_path_probe "$TP_H_NS" "$TP_I_POD" trident-main)
      if [ -z "$TP_I_RAW" ]; then
        TP_I_WHY=$(tp_exec_why)
        if [ -n "$TP_I_WHY" ]; then
          printf "   %-40s UNKNOWN -- hostPID: true, and the node pod could not be read: %s\n" "$TP_I_NODE" "$TP_I_WHY"
          tp_note_unread "the hostNQN probe on node $TP_I_NODE" "$TP_I_WHY"
        else
          printf "   %-40s UNKNOWN -- hostPID: true, and the node pod did not answer\n" "$TP_I_NODE"
          tp_note_unread "the hostNQN probe on node $TP_I_NODE" "the node pod did not answer"
        fi
        TP_I_UNKNOWN=$((TP_I_UNKNOWN + 1))
      elif echo "$TP_I_RAW" | grep -q 'nosh=unreadable'; then
        # The definitive answer needs no exec: Trident registers the hostNQN
        # it found on the TridentNode of that node.
        TP_I_NQN=""; TP_I_NQN_RC=0
        TP_RD_QUIET=1 tp_read "the TridentNode of $TP_I_NODE" "$TP_RD/tp-nqn.$TP_RUN" $K get tridentnodes.trident.netapp.io "$TP_I_NODE" -n "$TP_H_NS" -o jsonpath='{.spec.nqn}'
        TP_I_NQN_RC=$?
        TP_I_NQN=$(cat "$TP_RD/tp-nqn.$TP_RUN" 2>/dev/null); rm -f "$TP_RD/tp-nqn.$TP_RUN"
        if [ "$TP_I_NQN_RC" -eq 1 ]; then
          printf "   %-40s UNKNOWN -- hostPID: true, no shell in the node pod, and the TridentNode could not be read\n" "$TP_I_NODE"
          TP_I_UNKNOWN=$((TP_I_UNKNOWN + 1))
        elif [ -n "$TP_I_NQN" ]; then
          printf "   %-40s hostPID: true -- TridentNode.spec.nqn is set; Trident found a hostNQN here\n" "$TP_I_NODE"
        else
          printf "   %-40s UNKNOWN -- hostPID: true, no shell in the node pod, TridentNode.spec.nqn empty or absent\n" "$TP_I_NODE"
          tp_note_unread "the hostNQN of node $TP_I_NODE" "no shell in the node pod and TridentNode.spec.nqn empty or absent"
          TP_I_UNKNOWN=$((TP_I_UNKNOWN + 1))
        fi
      elif echo "$TP_I_RAW" | grep -q 'nvme_dir=no'; then
        printf "   %-40s hostPID: true, but no NVMe support here -- the convention does not apply\n" "$TP_I_NODE"
      elif echo "$TP_I_RAW" | grep -q 'real=yes' && echo "$TP_I_RAW" | grep -q 'hostprefixed=no'; then
        printf "   %-40s *** hostPID: true -- /etc/nvme/hostnqn exists, /host/etc/nvme/hostnqn does not ***\n" "$TP_I_NODE"
        TP_I_FLAGGED=$((TP_I_FLAGGED + 1))
      elif echo "$TP_I_RAW" | grep -q 'hostprefixed=yes'; then
        printf "   %-40s hostPID: true, and /host/etc/nvme/hostnqn exists too -- the convention matches here\n" "$TP_I_NODE"
      else
        printf "   %-40s UNKNOWN -- hostPID: true, and there is no hostnqn file in either place\n" "$TP_I_NODE"
        TP_I_UNKNOWN=$((TP_I_UNKNOWN + 1))
      fi
    fi
  done <<TP_I_LOOP
$TP_H_SAMPLE
TP_I_LOOP

  echo
  if [ "${TP_I_FLAGGED:-0}" -gt 0 ]; then
    echo "   *** THIS DEPLOYMENT USES hostPID; TRIDENT MAY NOT CALCULATE A HOSTNQN ***"
    echo "     This does not mean NVMe-TCP will fail on every node named above"
    echo "     — the risk condition is present. Confirm it against"
    echo "     TridentNode.spec.nqn once deployed, with tp plan."
  fi
  [ "${TP_I_UNKNOWN:-0}" -gt 0 ] && {
    echo "   $TP_I_UNKNOWN node(s) UNKNOWN. Read as 'not checked', never as"
    echo "   'the convention matches' -- the read may have failed."
  }
  [ "${TP_I_FLAGGED:-0}" -eq 0 ] && [ "${TP_I_UNKNOWN:-0}" -eq 0 ] && {
    echo "   no node checked shows the risk condition."
  }
fi

# ============================================================================
# J. MIGRATION TIMES. Only with --bench; otherwise one hint.
#
# tp-bench.sh does the writing (a temporary namespace, deleted by name when it
# ends); this file only starts it. tp-estimate then reads the inventory just
# written and the measurement, and its tables are added to the summary, so the
# report that goes back is one report.
# ============================================================================
tp_hint_bench() {
  cat <<'TP_HINT'
Want approximate migration times as well?
  Run: bash tp-pre.sh --bench --dest-sc <your Trident class>
  It creates a temporary namespace tp-bench with small volumes in each source
  class and in the destination class, and deletes all of it when it ends.
  It states the space and the time first and asks before it starts.
  Expect from one hour to many, depending on the storage and the size.
TP_HINT
}
TP_BENCH_FILES=""
if $TP_BENCH; then
  sec "J. MIGRATION TIMES - measured on this cluster, then estimated"
  TP_HERE=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
  TP_BENCH_OK=true
  if [ ! -f "$TP_HERE/tp-bench.sh" ] || [ ! -f "$TP_HERE/tp-estimate" ]; then
    echo "   NOT RUN: tp-bench.sh and tp-estimate must sit in the same directory as tp-pre.sh."
    echo "   Download both next to it and run this again."
    TP_BENCH_OK=false
  elif [ ! -f "$INV_JSON" ]; then
    echo "   NOT RUN: the inventory above was not written, so there is nothing to estimate."
    echo "   It needs python3. Install it and run this again."
    TP_BENCH_OK=false
  elif [ -z "$TP_BENCH_DEST" ]; then
    TP_TR=""; TP_TR_OK=true
    if tp_read "the StorageClass list (classes served by Trident)" "$TP_RD/tp-trsc.$TP_RUN" $K get storageclass -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.provisioner}{"\n"}{end}'; then
      TP_TR=$(awk '$2=="csi.trident.netapp.io"{print $1}' "$TP_RD/tp-trsc.$TP_RUN" | paste -sd, -)
    else
      TP_TR_OK=false
    fi
    rm -f "$TP_RD/tp-trsc.$TP_RUN"
    if ! $TP_TR_OK; then
      echo "   NOT RUN: --bench needs the destination class, and the list of classes could not be read to suggest one."
      echo "   Run: bash tp-pre.sh --bench --dest-sc <your Trident class>"
    elif [ -n "$TP_TR" ]; then
      echo "   NOT RUN: --bench needs the destination class. Classes served by Trident here: $TP_TR"
      echo "   Run: bash tp-pre.sh --bench --dest-sc <one of them>"
    else
      echo "   NOT RUN: --bench needs the destination class, and this cluster has no class served by Trident yet."
      echo "   Create the destination backend and its StorageClass first, then run:"
      echo "   bash tp-pre.sh --bench --dest-sc <that class>"
    fi
    TP_BENCH_OK=false
  fi
  if $TP_BENCH_OK; then
    if [ -z "$TP_BENCH_SRC" ]; then
      TP_BENCH_SRC=$(TP_J="$INV_JSON" TP_D="$TP_BENCH_DEST" python3 -c '
import json, os
rows = json.load(open(os.environ["TP_J"])).get("pvcs")
rows = rows if isinstance(rows, list) else []
print(",".join(sorted({r.get("storage_class") for r in rows
      if isinstance(r.get("storage_class"), str) and not r["storage_class"].startswith(("unknown", "static PV"))
      and r["storage_class"] != os.environ["TP_D"]})))' 2>/dev/null)
    fi
    if [ -z "$TP_BENCH_SRC" ]; then
      echo "   NOT RUN: no source class found in the inventory. Name them: --source-sc <class>[,<class>]"
    else
      TP_BENCH_IMG_ARG=""
      [ -n "$TP_BENCH_IMAGE" ] && TP_BENCH_IMG_ARG="--image $TP_BENCH_IMAGE"
      [ -n "$TP_BENCH_SIZE" ] && TP_BENCH_IMG_ARG="$TP_BENCH_IMG_ARG --size $TP_BENCH_SIZE"
      $TP_BENCH_YES && TP_BENCH_IMG_ARG="$TP_BENCH_IMG_ARG --yes"
      echo "   source classes: $TP_BENCH_SRC    destination class: $TP_BENCH_DEST"
      # shellcheck disable=SC2086
      bash "$TP_HERE/tp-bench.sh" --bench --source-sc "$TP_BENCH_SRC" --dest-sc "$TP_BENCH_DEST" --out-dir . $TP_BENCH_IMG_ARG $TP_BENCH_ARGS
      TP_BENCH_RC=$?
      TP_BENCH_JSON=$(ls -t "tp-bench-${CTX}-"*.json 2>/dev/null | head -n 1)
      if [ "$TP_BENCH_RC" -ne 0 ] || [ -z "$TP_BENCH_JSON" ]; then
        echo "   The measurement did not finish (exit $TP_BENCH_RC). No times were estimated."
        echo "   The namespace tp-bench is removed. The text above says why."
      else
        TP_EST="tp-estimate-${CTX}-${STAMP}"
        if python3 "$TP_HERE/tp-estimate" --assessment "$INV_JSON" --bench "$TP_BENCH_JSON" --out "$TP_EST"; then
          TP_BENCH_FILES="$TP_BENCH_JSON ${TP_BENCH_JSON%.json}.md ${TP_EST}.md ${TP_EST}-volumes.csv ${TP_EST}-namespaces.csv ${TP_EST}-cluster.csv ${TP_EST}.xlsx"
          if [ -f "$INV_MD" ] && [ -f "${TP_EST}.md" ]; then
            { echo; echo "## Migration times"; echo
              echo "Measured on this cluster by tp-bench.sh (\`$TP_BENCH_JSON\`), then estimated by tp-estimate."
              echo
              sed '1,/^## Whole cluster/{/^## Whole cluster/!d}' "${TP_EST}.md" | sed 's/^## /### /'; } >> "$INV_MD"
          fi
        else
          echo "   tp-estimate failed. The measurement is kept: $TP_BENCH_JSON"
          TP_BENCH_FILES="$TP_BENCH_JSON ${TP_BENCH_JSON%.json}.md"
        fi
      fi
    fi
  fi
else
  if [ -f "$INV_MD" ]; then { echo; tp_hint_bench | sed 's/^Want/## Want/;s/^  /    /'; } >> "$INV_MD"; fi
  echo
  tp_hint_bench
fi


hr
TP_UNREAD_N=$(tp_unread_count)
if [ "${TP_UNREAD_N:-0}" -gt 0 ]; then
  echo "  COULD NOT READ: $TP_UNREAD_N read(s) failed, and each is marked 'unknown' above. They are not 'none' and not 0."
  echo "  The count covers the reads this script makes of the cluster. It leaves out the node-load line (which prints the command's own message), the array and NFS-server probes, and the machine-readable inventory, which lists its own unreadable sections in its summary."
  sort -u "$TP_UNREAD_LOG" | sed 's/\t/  --  /; s/^/    /' | head -40
else
  echo "  reads that failed: 0   (counts the reads of the cluster made by this script, not the node-load line, the array and NFS-server probes or the machine-readable inventory)"
fi
hr
echo "  report:  $OUT"
echo "  csv:     $CSV   (one row per claim, for planning waves)"
[ -f "$INV_JSON" ] && echo "  json:    $INV_JSON   (the raw inventory)"
[ -f "$INV_MD" ] && echo "  summary: $INV_MD   (read this first: the risks, on top)"
echo "  bundle:  $TGZ   (the file to send back, built last from the ones above)"
echo "  and nothing else was written to this machine."
# the report is still being flushed through tee; give it a moment, then bundle
sync; sleep 1
# From here on nothing goes to the report, so that it can be rewritten.
exec >&3 2>&1
sleep 1
TP_REQUESTS=""
if [ -s "$TP_RD_DIR/cache/requests.log" ]; then
  TP_REQUESTS="tp-pre-${CTX}-${STAMP}-requests.log"
  { echo "# every command this run sent to the cluster through $TP_CLI, in order (ONTAP requests are not listed)"
    cat "$TP_RD_DIR/cache/requests.log"; } > "$TP_REQUESTS"
fi
tp_alias_array "$OUT" "$CSV" "$INV_JSON" "$INV_MD" ${TP_REQUESTS:-} $TP_BENCH_FILES
TP_BUNDLE=""
for f in "$OUT" "$CSV" "$INV_JSON" "$INV_MD" ${TP_REQUESTS:-} $TP_BENCH_FILES; do [ -f "$f" ] && TP_BUNDLE="$TP_BUNDLE $f"; done
# shellcheck disable=SC2086
if [ "${TP_ALIAS_FAILED:-0}" = 1 ]; then
  echo "  *** DO NOT SEND these files: the management address of the array could not be replaced in them. $TGZ was not built. ***"
elif tar czf "$TGZ" $TP_BUNDLE 2>/dev/null; then
  echo "  SEND:    $TGZ   ($(du -h "$TGZ" | cut -f1))"
  echo "           Send that file, not a copy of this screen: the screen shows the management address of the array."
else
  echo "  could not build $TGZ - send the files above one by one"
fi
hr

# ============================================================================
if [ -n "$TP_RD_DIR" ]; then rm -rf "$TP_RD_DIR"; fi
if [ "${TP_INV_RC:-0}" -ne 0 ]; then
  echo
  echo "*** INCOMPLETE: the inventory step failed (rc=$TP_INV_RC), so there is no JSON and no summary. ***"
  exit 1
fi
