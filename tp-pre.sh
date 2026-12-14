#!/usr/bin/env bash
# ============================================================================
# tp-pre.sh — Trident Port pre-engagement inventory.
#
# WHAT IT IS FOR
#
# Everything needed to walk away from a customer's cluster and, without going
# back, DESIGN THE DESTINATION and PROPOSE THE WHOLE MIGRATION:
#
#   * which backends and StorageClasses would have to be built, and why
#   * every namespace, every claim, what holds it, and how it would be cut
#   * the totals the destination has to be sized against
#   * a CSV, so waves can be planned in a spreadsheet rather than a terminal
#
# It answers the second question too — is this cluster migratable at all —
# but that is the easy half. The hard half is walking away with enough.
#
# Changes nothing in the estate. Every command is `get`, `version`, `auth can-i`
# or a REST GET against ONTAP, with exceptions that are each named where they
# run and that are OFF unless asked for:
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
# A shape, never data. Secrets are not read. Environment variable values are
# not collected, and a dump for a machine is a separate job. This one prints
# tables a person reads.
#
# TWO SECTIONS, BECAUSE ACCESS DIFFERS
#
#   Kubernetes    always. Needs only kubectl (or oc).
#   The array     only if ONTAP credentials are to hand. Skipped cleanly
#                 otherwise, with the exact commands to hand to whoever does
#                 have them.
#
# USAGE
#   ./tp-pre.sh                        every namespace holding a claim
#   ./tp-pre.sh -n prod-a,prod-b       only these
#   ./tp-pre.sh --no-internal          do not print our design at the end
#   ./tp-pre.sh --count-files          also count files per claim (find, bounded by
#                                      TP_COUNT_TIMEOUT s / TP_COUNT_CAP files per
#                                      claim and TP_COUNT_MAX_PVCS claims; execs a
#                                      read-only find in the pod that mounts it)
#   ./tp-pre.sh --probe-pull           also run a pod to test the image pull (CREATES a
#                                      pod, then deletes it) - off by default
#   ./tp-pre.sh --probe-pull --probe-image <registry>/<image>:<tag>
#                                      the same test with an image your registry serves
#                                      (or set TP_PROBE_IMAGE), default alpine:3.19
#   ./tp-pre.sh --bench --dest-sc <class>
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
#                                      (see ./tp-bench.sh --help)
#   ./tp-pre.sh --read-timeout 600     seconds allowed to each batch read (default 300)
#   ./tp-pre.sh --node-debug           oc only: when the node plugin has no shell,
#                                      read the node with a temporary `oc debug node`
#                                      pod (oc deletes it on exit)
#   ONTAP_MGMT_LIF=1.2.3.4 ONTAP_USER=admin ./tp-pre.sh
#                                      asks for the password without echoing it; if
#                                      ONTAP_PASS is already set it is used as is
#
# LEAVES ON THEIR DISK
#   tp-pre-<context>-<date>.txt        the report, as printed
#   tp-pre-<context>-<date>.csv        one row per claim, for planning
#
# AND NOTHING ELSE. The destination we would build is OURS, and it used to be
# written beside those two as a third file labelled INTERNAL. A label on a
# file left on somebody else's disk protects nothing: it is on their disk. So
# it is PRINTED ON THE TERMINAL at the end of the run, between two markers,
# and never written anywhere. Copy it out of the scrollback; the design work
# happens on our side, and what the customer gets is the finished plan.
# ============================================================================
set -uo pipefail

NS_FILTER=""
TP_PRINT_INTERNAL=true
TP_NODE_DEBUG=false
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
    # For a shared screen. The design is ours either way; this is the switch
    # for the one situation where the customer is watching the terminal.
    --no-internal) TP_PRINT_INTERNAL=false; shift ;;
    # OpenShift only. Sections H and I read the node plugin by exec; when its
    # container has no shell and no cat, the only way left to read a node is a
    # temporary privileged pod (`oc debug node/<n>`). Off unless asked for.
    --node-debug) TP_NODE_DEBUG=true; shift ;;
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
    -h|--help) grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

# `oc` is kubectl plus OpenShift's own resources, so prefer it when present.
K=kubectl; command -v oc >/dev/null 2>&1 && K=oc
command -v "$K" >/dev/null 2>&1 || { echo "no kubectl or oc in PATH" >&2; exit 1; }
$K version >/dev/null 2>&1 || $K get --raw=/version >/dev/null 2>&1 || {
  echo "cannot reach the cluster API — check your kubeconfig" >&2; exit 1; }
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
# is where our own destination design goes at the end.
exec 3>&1
exec > >(tee "$OUT") 2>&1

# provisioned, free, used — all in bytes; used 0 means "we could not see it".
# A function rather than an inline if, so the three verdicts can be exercised
# without an array: this is the sentence a proposal gets written from, and
# getting it backwards is worse than not printing it.
tp_fit_verdict() {
  _prov=$1; _free=$2; _used=${3:-0}
  if [ "$_free" -ge "$_prov" ]; then
    echo "   FITS even if every claim were thick-provisioned."
  elif [ "$_used" -gt 0 ] && [ "$_free" -ge "$_used" ]; then
    echo "   *** DOES NOT FIT ON PROVISIONED SIZE — fits on used ***"
    echo "     The bytes that have to move fit in the space that is free."
    echo "     The PROVISIONED total does not, so the destination volumes"
    echo "     have to be thin as well, and an autogrow that reaches the"
    echo "     provisioned total will fill the aggregate."
  elif [ "$_used" -gt 0 ]; then
    echo "   *** DOES NOT FIT ***"
    echo "     Not even the used bytes fit in the free space. This is a"
    echo "     sizing conversation before it is a migration conversation,"
    echo "     and better had now than with the first wave already stopped."
  else
    echo "   *** CANNOT SAY — provisioned does not fit and used is unknown ***"
    echo "     Do not report this as a fit or as a failure. Get the used"
    echo "     figure from whoever owns the source, then decide."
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
  _e="${_o}.err"
  "$@" >"$_o" 2>"$_e"; _rc=$?
  if [ "$_rc" -eq 0 ]; then rm -f "$_e"; return 0; fi
  if grep -qiE "doesn't have a resource type|the server could not find the requested resource|no matches for kind|\(NotFound\)" "$_e" 2>/dev/null; then
    rm -f "$_e"; : > "$_o"; return 2
  fi
  _y=$(tp_why_of "$_e" "$_rc"); rm -f "$_e"; : > "$_o"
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

# ── WHO OWNS A WORKLOAD ─────────────────────────────────────────────────────
#
# THE SAME QUESTION THE ENGINE ASKS, ASKED THE SAME WAY.
#
# This used to walk `ownerReferences` over `deploy,sts` and stop there, which
# is HALF of the product's method and the weaker half. Measured on a
# lab cluster on 19-aug-2026: `demo-presentation/postgresql/shop-db` existed, with its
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
# same name". In the same test lab a bare `StatefulSet/db` carries no owner and
# no CR, and matching on name alone would turn every hand-made StatefulSet
# into an operated one the moment something in the namespace shares its name.
# A label convention is evidence about somebody else's cluster; it is checked
# before it is acted on.
#
# DaemonSets are read too. One holds a claim in a test namespace, and a
# `get deploy,sts` never saw it.

#   Kinds we have a tested stop recipe for. Generated from the product's
#   operator catalogue; a test fails if the two drift. Embedded rather than
#   imported because this script is one file copied to a jumphost with
#   nothing installed.
#   "RedisFailover" REMOVED, 20-sep-2026: spotahome/redis-operator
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

#   THE DATA ENGINES WE RECOGNISE, AND WHAT A COPY OF THE VOLUME MISSES.
#
#   WHY THIS IS IN A PRE-ASSESSMENT AT ALL. Measured on a lab cluster, 19-aug-2026:
#   a Redis started with `--save "" --appendonly no` — a legitimate and common
#   configuration — held 5000 keys in memory and ZERO files on its volume.
#   `tp auto` copied it, validated it, cut it over, reported
#   `copied 1 · validated 1 · cut over 1`, exited 0 and called the two trees
#   identical. They were. Afterwards `DBSIZE` returned 0. We copied the
#   nothing faithfully and signed it as a success, and no check we have could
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
#   and stopped there, and "there is an operator here" and "we can stop it"
#   are different sentences. A namespace whose operator refuses zero is a
#   namespace that may be copied HOT — and everything the engines above need
#   before a copy is worth anything applies to exactly those.
#
#   Generated from the product's registry; the drift test fails in
#   both directions, because a kind missing here is a hot copy nobody warned
#   about and a kind invented here is a window we asked for and did not need.
TP_REFUSES_ZERO="Cluster|CouchbaseCluster|CrdbCluster|InnoDBCluster|KafkaNodePool|MongoDBCommunity|MySQLCluster|OpenshiftArtifactoryHa|PostgresCluster|Seaweed|TemporalCluster|Tenant|ZookeeperCluster|cluster|couchbasecluster|crdbcluster|innodbcluster|kafkanodepool|mongodbcommunity|openshiftartifactoryha|postgrescluster|seaweed|temporalcluster|tenant|zookeepercluster"

#   The CRDs section G2 looks for, as Kind=resource pairs: one per entry of
#   the product's operator registry, plus Strimzi's Kafka, which
#   it handles outside the registry. A resource with a dot is
#   plural.group and is matched on both; one without is matched on kind alone.
#   Generated, not typed: a test fails on drift.
TP_REGISTRY_CRDS="ActiveMQArtemis=activemqartemises.broker.amq.io;Alertmanager=alertmanagers.monitoring.coreos.com;CassandraDatacenter=cassandradatacenters.cassandra.datastax.com;Central=centrals.platform.stackrox.io;ClickHouseInstallation=clickhouseinstallations.clickhouse.altinity.com;ClickHouseKeeperInstallation=clickhousekeeperinstallations.clickhouse-keeper.altinity.com;Cluster=clusters.postgresql.cnpg.io;CouchbaseCluster=couchbaseclusters.couchbase.com;CrdbCluster=crdbcluster;DevWorkspace=devworkspaces.workspace.devfile.io;Dragonfly=dragonflies.dragonflydb.io;Elasticsearch=elasticsearches.elasticsearch.k8s.elastic.co;Elasticsearch.logging.openshift.io=elasticsearches.logging.openshift.io;EtcdCluster=etcdclusters.etcd-operator.cozystack.io;EtcdCluster.etcd.aenix.io=etcdclusters.etcd.aenix.io;Hazelcast=hazelcasts.hazelcast.com;InnoDBCluster=innodbclusters.mysql.oracle.com;KafkaNodePool=kafkanodepool;Keycloak=keycloaks.k8s.keycloak.org;MariaDB=mariadb;Milvus=milvuses.milvus.io;MongoDB=mongodb.mongodb.com;MongoDBCommunity=mongodbcommunity;MySQLCluster=mysqlclusters.moco.cybozu.com;MysqlCluster=mysqlclusters.mysql.presslabs.org;NexusRepo=nexusrepos.sonatype.com;OpenSearchCluster=opensearchclusters.opensearch.org;OpenshiftArtifactoryHa=openshiftartifactoryhas.charts.helm.k8s.io;PerconaServerMongoDB=perconaservermongodbs.psmdb.percona.com;PerconaXtraDBCluster=perconaxtradbclusters.pxc.percona.com;PostgresCluster=postgresclusters.postgres-operator.crunchydata.com;Prometheus=prometheuses.monitoring.coreos.com;RabbitmqCluster=rabbitmqclusters.rabbitmq.com;RedisCluster=redisclusters.redis.redis.opstreelabs.in;RedisEnterpriseCluster=redisenterpriseclusters.app.redislabs.com;ScyllaCluster=scyllaclusters.scylla.scylladb.com;Seaweed=seaweeds.seaweed.seaweedfs.com;SolrCloud=solrclouds.solr.apache.org;TemporalCluster=temporalclusters.temporal.io;Tenant=tenants.minio.min.io;ThanosRuler=thanosrulers.monitoring.coreos.com;TidbCluster=tidbclusters.pingcap.com;VMCluster=vmclusters.operator.victoriametrics.com;Valkey=valkeys.hyperspike.io;VirtualMachine=virtualmachines.kubevirt.io;ZookeeperCluster=zookeeperclusters.zookeeper.pravega.io;postgresql=postgresql;Kafka=kafkas.kafka.strimzi.io"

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
#                     which is not ours to decide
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

#   Us. The Trident Port operator owns the product's own Deployment through a
#   TridentPort CR, so a run in a cluster where we are already installed
#   listed US as an unknown operator to go and validate. Excluded by KIND AND
#   API GROUP, not by namespace or name: a customer can install us anywhere,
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
  _tmp="/tmp/tp-argo.$$"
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
echo "  client   $K        context  $CTX"
echo "  date     $(date -u +%Y-%m-%dT%H:%M:%SZ)"
$HAVE_JQ || echo "  NOTE: jq is missing. The per-claim detail and the CSV need it."

# ── which namespaces ────────────────────────────────────────────────────────
if [ -n "$NS_FILTER" ]; then
  NAMESPACES=$(echo "$NS_FILTER" | tr ',' ' ')
else
  TP_NS_UNREAD=""
  if tp_read "the claim list (needed to find the namespaces)" "$TP_RD/tp-ns.$TP_RUN" $K get pvc -A --no-headers; then
    NAMESPACES=$(awk '{print $1}' "$TP_RD/tp-ns.$TP_RUN" | sort -u)
  else
    NAMESPACES=""; TP_NS_UNREAD=$(tail -n 1 "$TP_UNREAD_LOG" | cut -f2)
  fi
  rm -f "$TP_RD/tp-ns.$TP_RUN"
fi
NS_COUNT=$(echo "$NAMESPACES" | tr ' ' '\n' | grep -c . || echo 0)

# ============================================================================
sec "A. CAN THIS CLUSTER MIGRATE AT ALL"

# An inventory of an estate that is still coming up reads EXACTLY like an
# inventory of a settled one, and that is the whole danger. Measured on a
# lab cluster on 19-aug-2026: this ran minutes after the estate was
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
# timezone. Measured here, TZ=CEST, on a timestamp generated seconds earlier:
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
    echo "   The destination does not exist yet. Building it is our job."
  fi
elif [ "$TP_T_RC" -ne 0 ] || $TP_T_CRD_UNREAD; then
  echo "   unknown: the Deployments or the TridentOrchestrator CRD of this cluster could not be"
  echo "   read, so whether Trident or its operator is installed was NOT checked."
  [ -n "$TP_T_DEPLOYS_WHY$TP_T_ORCH_WHY" ] && echo "   kubectl said: ${TP_T_DEPLOYS_WHY:-$TP_T_ORCH_WHY}"
else
  echo "   NOT INSTALLED — no Trident operator, no orchestrator and no controller found in any"
  echo "   namespace. The destination does not exist yet. Building it is our job."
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
if [ "$K" = oc ]; then oc adm top nodes 2>&1; else $K top nodes 2>&1; fi | sed 's/^/   /' | head -6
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
    [ "$TP_NM_NODES_OK" = 1 ] || TP_NM_WHY=$(tail -n 1 "$TP_UNREAD_LOG" | cut -f2)
    TP_RD_QUIET=1 tp_read "the pod list (cluster-wide)" "$TP_NM_DIR/pods" $K get pods -A -o json && TP_NM_PODS_OK=1
    TP_RD_QUIET=1 tp_read "the node metrics" "$TP_NM_DIR/metrics" $K get --raw /apis/metrics.k8s.io/v1beta1/nodes \
      && jq -e '(.items // []) | length > 0' "$TP_NM_DIR/metrics" >/dev/null 2>&1 && TP_NM_METRICS_OK=1
    [ "$TP_NM_PODS_OK" = 1 ] || echo '{"items":[]}' >"$TP_NM_DIR/pods"
    [ "$TP_NM_METRICS_OK" = 1 ] || echo '{"items":[]}' >"$TP_NM_DIR/metrics"
  fi
  if [ "$TP_NM_NODES_OK" != 1 ]; then
    echo "   unknown: the nodes could not be read${TP_NM_WHY:+ ($TP_NM_WHY)}."
  else
    echo "   XCP starts with ${TP_XCP_MIN_MIB} MiB free on the node. One copier takes about ${TP_XCP_COPIER_MIB} MiB and a verify about ${TP_XCP_VERIFY_MIB} MiB."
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
    [ "$TP_NM_PODS_OK" = 1 ] || echo "   Pod requests unknown: the pods could not be read, so no node count by requests is given."
    if [ "$TP_NM_METRICS_OK" != 1 ]; then
      echo "   Free now: not available. There is no metrics server (or it was not readable) here,"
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
tp_show "the TridentBackendConfig list" $K get tbc -n trident -o custom-columns=NAME:.metadata.name,BACKEND:.spec.backendName,DRIVER:.spec.storageDriverName,SVM:.spec.svm,MGMT:.spec.managementLIF,DATA:.spec.dataLIF,PREFIX:.spec.storagePrefix,SECRET:.spec.credentials.name --no-headers
tp_show "the TridentBackend list" $K get tbe -n trident -o custom-columns=NAME:.metadata.name,BACKEND:.backendName,STATE:.state,ONLINE:.online --no-headers
echo "   Anything but online provisions nothing, and the failure shows up on"
echo "   a PVC stuck Pending rather than on the backend."
if tp_read "the tridentctl backend list" "$TP_RD/tp-tctl.$TP_RUN" $K exec -n trident deploy/trident-controller -c trident-main -- tridentctl get backend -o json; then
{ $HAVE_JQ && jq -r '.items[]? |
        # tridentctl nests everything under .config and spells the driver
        # differently from the TBC. Reading the TBC key here printed a null
        # driver and an empty object for the prefix on a real cluster.
        "   \(.name)\t\(.config.storageDriverName // .storageDriverName // "-")" +
        "\tsvm=\(.config.svm // "-")" +
        "\tmgmt=\(.config.managementLIF // "-")" +
        "\tdata=\(.config.dataLIF // "-")" +
        "\tprefix=\(if (.config.storagePrefix|type) == "string" then .config.storagePrefix else "-" end)"' \
      || cat; } 2>/dev/null < "$TP_RD/tp-tctl.$TP_RUN"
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
which one it is, and the pre-assessment used to say nothing. This reads it
from the cluster and states it in one line.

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

Nothing in this module has been measured against a real Ceph stretch cluster.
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
printf 'namespace,claim,storageClass,volumeMode,accessModes,size,holder,ownerKind,fromTemplate,cutover,pod,pv,tridentBackend,fsType,labels,annotations,operator,operatorSupported,olmCsv,gitops,helmRelease,platform,route,destNameNote\n' > "$CSV"

for NS in $NAMESPACES; do
  [ -z "$NS" ] && continue
  echo
  echo "── $NS ─────────────────────────────────────────────────────────"
  tp_show "the claims of namespace $NS" $K get pvc -n "$NS" -o custom-columns=NAME:.metadata.name,SC:.spec.storageClassName,MODE:.spec.volumeMode,ACCESS:.spec.accessModes,SIZE:.status.capacity.storage,PHASE:.status.phase --no-headers

  if $HAVE_JQ; then
    echo "   workloads:"
    tp_read "the workloads of namespace $NS" /tmp/tp-w.$$ $K get deploy,sts,ds -n "$NS" -o json || true
    jq -r '.items[]? |
      "     \(.kind)/\(.metadata.name)  replicas=\(.spec.replicas // 1)" +
      # Declared is not running. A StatefulSet that says replicas=3 with one
      # pod up produces one claim, and the report then reads as if we had
      # missed two. Say which it is, because a claim whose pod never started
      # may also hold nothing.
      (if ((.status.readyReplicas // 0) != (.spec.replicas // 1))
       then "  (\(.status.readyReplicas // 0) actually ready)" else "" end) +
      "  owner=\(((.metadata.ownerReferences // []) | map(.kind) | join(",")) // "-")" +
      (if ((.spec.volumeClaimTemplates // []) | length) > 0
       then "  vct=\((.spec.volumeClaimTemplates | map(.metadata.name) | join(",")))  -> PV-SWAP cutover"
       else "" end)' /tmp/tp-w.$$ 2>/dev/null

    # An operator above any of them means scaling what it manages achieves
    # nothing, because it reconciles back in seconds. Asked through the same
    # function section D uses — this line used to have its own weaker copy of
    # the question, and a namespace could be called operator-free here and
    # operator-owned there.
    OPERATOR=$(tp_operator_owners "$NS" /tmp/tp-w.$$ | awk -F'\t' '$3 != "ours"' | sort -u)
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
    tp_read "the pods of namespace $NS" /tmp/tp-p.$$ $K get pods -n "$NS" -o json || true

    echo "   what mounts what:"
    jq -r '
      .items[]? | . as $p | ($p.spec.volumes // [])[] |
      select(.persistentVolumeClaim) |
      "     \($p.metadata.name) -> \(.persistentVolumeClaim.claimName)"' /tmp/tp-p.$$ 2>/dev/null

    # Things that hold a claim and are NOT running right now. A CronJob has
    # no pod between firings, so it appears in neither the workload list nor
    # in what-mounts-what — and then it fires at three in the morning, in the
    # middle of the window, and takes the claim while the copy is running.
    # This is the one class of holder that cannot be found by looking at what
    # is up.
    SCHEDULED=""
    tp_read "the CronJobs and Jobs of namespace $NS" /tmp/tp-s.$$ $K get cronjob,job -n "$NS" -o json || echo '{"items":[]}' > /tmp/tp-s.$$
    SCHEDULED=$(jq -r '
      .items[]? | . as $w
      | ((.spec.jobTemplate.spec.template.spec.volumes // [])
         + (.spec.template.spec.volumes // []))[]
      | select(.persistentVolumeClaim)
      | "     \(.persistentVolumeClaim.claimName)  <- \($w.kind)/\($w.metadata.name)"
        + (if $w.spec.schedule then "  schedule: \($w.spec.schedule)" else "" end)
        + (if $w.spec.suspend == true then "  (SUSPENDED)" else "" end)' \
      /tmp/tp-s.$$ 2>/dev/null | sort -u)
    rm -f /tmp/tp-s.$$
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
      /tmp/tp-p.$$ 2>/dev/null | sort -u)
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
      | "     \(.claim) is mounted at subPath \($m.subPath)"' /tmp/tp-p.$$ 2>/dev/null | sort -u)
    [ -n "$SUBPATHS" ] && { echo "   mounted with a subPath:"; echo "$SUBPATHS"; }

    # one CSV row per claim. holder/ownerKind/fromTemplate/cutover thread
    # together data this loop already computed above (the workload/VCT read,
    # and the pod read just above) instead of leaving them empty.
    # pv and tridentBackend are the two genuinely new reads that finding
    # asked for; labels was sitting unused in the same PVC JSON already
    # fetched below. fsType and annotations: fsType comes from
    # $scfstype, same StorageClass-name lookup pattern as $sctbc above it;
    # annotations reads the same PVC JSON as labels, one line down.
    if tp_read "the claim detail of namespace $NS, so no CSV row was written for it" /tmp/tp-c.$$ $K get pvc -n "$NS" -o json; then
    jq -r --arg ns "$NS" \
      --slurpfile tpw /tmp/tp-w.$$ --slurpfile tpp /tmp/tp-p.$$ \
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
       ( (($c.metadata.labels // {}) | to_entries | map("\(.key)=\(.value)") | join("|")) as $lbls
         | if $lbls == "" then "-" else $lbls end ),
       ( (($c.metadata.annotations // {}) | to_entries | map("\(.key)=\(.value)") | join("|")) as $annos
         | if $annos == "" then "-" else $annos end ),
       # The last eight columns (who manages the claim, and its route) are filled in
       # by the inventory step below, which reads the owners. Until then, and if
       # that step cannot run, they say so: never empty, never "none".
       "unknown", "unknown", "unknown", "unknown", "unknown", "unknown", "unknown", "unknown"
      ] | @csv' /tmp/tp-c.$$ >> "$CSV" 2>/dev/null
    fi
    rm -f /tmp/tp-w.$$ /tmp/tp-p.$$ /tmp/tp-c.$$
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
       jq -r '.items[]? |
  "   \(.metadata.namespace)/\(.metadata.name)  dest=\(.spec.destination.namespace)  sync=\(.spec.syncPolicy)"' "$TP_RD/tp-argo.$TP_RUN" 2>/dev/null \
         || { tp_note_unread "the Argo CD Application list" "jq could not parse it"; echo "   unknown: the Argo CD Application list could not be parsed."; }
     else cat "$TP_RD/tp-argo.$TP_RUN"; fi ;;
  2) echo "   no Argo CD" ;;
esac
rm -f "$TP_RD/tp-argo.$TP_RUN"
tp_show "the Flux Kustomization list" $K get kustomizations.kustomize.toolkit.fluxcd.io -A --no-headers -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,SUSPEND:.spec.suspend
[ $? -eq 2 ] && echo "   no Flux"
echo "   'automated: {}' — an EMPTY dict — IS auto-sync. The key is the"
echo "   switch, not its contents, which is why the whole syncPolicy prints."
echo
tp_argo_probe

echo
echo "-- Anything that owns or re-creates a claim (provisioner-agnostic) --"
echo "   It does not matter whether it is a database operator, a KubeVirt VM,"
echo "   a Harvester VM or something we have never seen. What matters is that"
echo "   a controller references the claim and will put back what we change."
TP_SWEEP_RES=""; TP_SWEEP_BAD=""
if tp_read "the list of resource types (for the sweep of controllers that reference a claim)" "$TP_RD/tp-apires.$TP_RUN" $K api-resources --namespaced=true --verbs=list -o name; then
  TP_SWEEP_RES=$(cat "$TP_RD/tp-apires.$TP_RUN")
fi
rm -f "$TP_RD/tp-apires.$TP_RUN"
for R in $(printf '%s\n' "$TP_SWEEP_RES" \
           | grep -vE '^(pods|events|endpoints|configmaps|secrets|serviceaccounts|services|controllerrevisions\.apps|endpointslices\.discovery\.k8s\.io|leases\.coordination\.k8s\.io|persistentvolumeclaims|replicasets\.apps|deployments\.apps|statefulsets\.apps|daemonsets\.apps)$'); do
  if TP_RD_QUIET=1 tp_read "the $R list (sweep for controllers that reference a claim)" "$TP_RD/tp-sweep.$TP_RUN" $K get "$R" -A -o json; then
    HITS=$(grep -oE '"(claimName|persistentVolumeClaimName)": *"[^"]+"' "$TP_RD/tp-sweep.$TP_RUN" | sort -u | head -6)
    [ -n "$HITS" ] && echo "   $R -> $(echo "$HITS" | tr '\n' ' ')"
  elif [ $? -eq 1 ]; then
    TP_SWEEP_BAD="$TP_SWEEP_BAD $R"
  fi
  rm -f "$TP_RD/tp-sweep.$TP_RUN"
done
if [ -n "$TP_SWEEP_BAD" ]; then
  echo "   unknown: these resource types could not be read, so nothing is known about what they reference:"
  echo "  $TP_SWEEP_BAD" | fold -s -w 90 | sed 's/^/   /'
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
echo "-- OPERATORS: what owns the workloads, and do we have a stop for it --"
# The detection is tp_operator_owners, defined at the top of this file: an
# ownerReference, and where there is none the label conventions the product's
# own registry records, with the custom resource confirmed to exist.
if $HAVE_JQ; then
  FOUND=""; UNCLAIMED_ALL=""; TP_OWNERS_UNREAD=""
  for NS in $NAMESPACES; do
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
  # AND CAN WE STOP IT. Naming the operator is half the question, and it is
  # the half that reads as the whole one. "There is a CrdbCluster here" and
  # "we can take this application down cleanly" are different sentences, and
  # the report only ever printed the first: on a lab cluster, `CrdbCluster/shop-crdb`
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
  TP_OPERATORS_TSV=$(echo "$THEIRS" | while IFS=$'\t' read -r NS KIND NAME HOW; do
    [ -n "$KIND" ] || continue
    OTHER_N=$(echo "$THEIRS" | awk -F'\t' -v k="$KIND" -v ns="$NS" \
              '$2 == k && $1 != ns {print $1}' | sort -u | grep -c . || true)
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$NS" "$KIND" "$NAME" "$HOW" \
      "$(tp_stop_strategy "$KIND" "${OTHER_N:-0}")" "${OTHER_N:-0}"
  done)
  if [ -n "$TP_OWNERS_UNREAD" ]; then
    echo "   unknown: the operators of these namespaces could not be worked out, so a namespace"
    echo "   missing from the list below is not known to be operator-free:"
    printf '%s' "$TP_OWNERS_UNREAD"
    echo
  fi
  if [ -z "$THEIRS" ] && [ -n "$TP_OWNERS_UNREAD" ]; then
    echo "   no operator was found in the namespaces that could be read."
  elif [ -z "$THEIRS" ]; then
    echo "   none — every workload holding a claim is a plain Deployment,"
    echo "   StatefulSet or DaemonSet, so stopping is a scale to zero."
  else
    echo "$TP_OPERATORS_TSV" | while IFS=$'\t' read -r NS KIND NAME HOW STRAT OTHER_N; do
      [ -n "$KIND" ] || continue
      if echo "$KIND" | grep -qE "^($TP_KNOWN_OPERATORS)$"; then
        printf '   %-14s %s/%s   KNOWN — we have a tested stop for this kind\n' "$NS" "$KIND" "$NAME"
      elif echo "$KIND" | grep -qE "^($TP_REGISTRY_OPERATORS)$"; then
        # THREE ANSWERS, and this used to print two. The product's registry
        # knows far more kinds than the lab has installed and run, and a kind
        # the registry knows was called "not in our catalogue" on the line
        # above its own stop recipe.
        printf '   %-14s %s/%s   IN OUR REGISTRY — not one we have run in our own lab\n' "$NS" "$KIND" "$NAME"
        echo "                  The product knows this kind and how to stop it, but that"
        echo "                  stop has not been confirmed on a cluster of ours. Validate"
        echo "                  it against their cluster before the window:"
        echo "                  tp compat validate-operator-scaling.sh"
      else
        printf '   %-14s %s/%s   *** NOT IN OUR CATALOGUE ***\n' "$NS" "$KIND" "$NAME"
        echo "                  Validate the stop against their cluster before"
        echo "                  the window: tp compat validate-operator-scaling.sh"
      fi
      # THE TWO REASONS ARE NOT THE SAME SENTENCE, and the report used to be
      # able to say only one of them. "Its CRD forbids zero" is a fact about
      # the operator, checkable, and nothing will ever change it. "Nobody has
      # studied this kind" is a fact about US, and the answer to it is an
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
            echo "                  *** AND IT IS NOT OURS TO HOLD ***"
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
    echo "    not listed above. It is ours, it holds none of their workloads,"
    echo "    and listing it asks them to validate a stop for us.)"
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

if [ "$K" = "oc" ]; then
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
  echo "   does NOT grant — that is what trident-port-nfs-import is for."
fi

# ============================================================================
sec "E. TOTALS — what the destination has to be sized against"

TP_PVC_ALL="$TP_RD/tp-allpvc.$TP_RUN"; TP_PVC_ALL_OK=false
$HAVE_JQ && tp_read "the claim list (cluster-wide totals)" "$TP_PVC_ALL" $K get pvc -A -o json && TP_PVC_ALL_OK=true
if $HAVE_JQ && ! $TP_PVC_ALL_OK; then
  echo "   The totals below were not computed. A total of 0 would be a statement about the cluster, and this is not one."
elif $HAVE_JQ; then
  jq -r '
    [.items[]? | {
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
    , "   of those, BOUND       \($real | length)   <- only these can migrate"
      + (if ($unbound | length) > 0
         then "\n   NEVER BOUND           \($unbound | length)   *** no PV, no data, nothing to copy ***"
         else "" end)
    , "   total provisioned     \(($real | map(.bytes) | add // 0) / 1073741824 | floor) GiB   (bound only)"
    , "   largest single claim  \(($real | map(.bytes) | max // 0) / 1073741824 | floor) GiB"
    , "   raw block claims      \($real | map(select(.mode == "Block")) | length)   (dd over the whole device)"
    , "   RWX claims            \($real | map(select(.rwx)) | length)   (needs a NAS destination)"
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
    [.items[]? | select(.status.phase == "Bound")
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
echo "   WHAT THIS DECIDES ABOUT THE DESTINATION WE BUILD:"
echo "     any RWX claim      -> a NAS backend is required; SAN cannot serve it"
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
    # Kubernetes -- checked on a live cluster, 18-aug-2026: a qtree volume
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
    # of them. Measured on a lab cluster on 18-aug-2026: a placeholder password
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
        echo "     ONTAP_API_BASE=https://127.0.0.1:9443/api ./tp-pre.sh"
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
  echo "$BODY" | { $HAVE_JQ && jq -r '"   \(.name)   \(.version.full // "?")"' || sed 's/^/   /'; } 2>/dev/null
  echo "-- Aggregates and free space (the destination has to fit) --"
  curl -sk --max-time 20 $AUTH "$ONTAP_BASE/storage/aggregates?fields=name,space.block_storage.available,space.block_storage.size" 2>/dev/null \
    | { $HAVE_JQ && jq -r '.records[]? | "   \(.name)  free=\((.space.block_storage.available // 0)/1073741824|floor) GiB  of \((.space.block_storage.size // 0)/1073741824|floor) GiB"' || cat; } 2>/dev/null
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
    # be moved overstates every window we would ever give them.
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
      # is how a lab result gets quoted about production.
      if [ "$((SRC_USED * 100))" -lt "$TP_BOUND_BYTES" ]; then
        echo
        echo "   *** THE SOURCE IS ESSENTIALLY EMPTY ***"
        echo "     Under 1% of what is provisioned has been written. Any"
        echo "     answer below about whether it fits is true and proves"
        echo "     nothing: there is nothing to move yet. Expect this on a"
        echo "     lab. On a customer's estate it means the claims were"
        echo "     provisioned and never used, which is its own finding."
      fi
    else
      echo "   actually used                       NOT VISIBLE from here"
      echo "     No volume on this array looks like a Trident volume, so the"
      echo "     source is somewhere else. Ask for its USED figure before"
      echo "     promising anything: provisioned is not what has to move."
    fi
    echo
    tp_fit_verdict "$TP_BOUND_BYTES" "$AGG_FREE" "$SRC_USED"
    echo "   Snapshot reserve and SnapMirror overhead are ON TOP of this."
  else
    echo "   NOT COMPUTED — needs jq and a claim total from section E."
  fi

  echo "-- SVMs and the protocols they actually serve --"
  curl -sk --max-time 20 $AUTH "$ONTAP_BASE/svm/svms?fields=name,state,nfs.enabled,iscsi.enabled" 2>/dev/null \
    | { $HAVE_JQ && jq -r '.records[]? | "   \(.name)  \(.state)  nfs=\(.nfs.enabled // false)  iscsi=\(.iscsi.enabled // false)"' || cat; } 2>/dev/null
  echo "   nfs.enabled creates the protocol; it does NOT start the service."
  echo "-- Licences --"
  for L in snapmirror flexclone nfs iscsi; do
    printf '   %-11s ' "$L"
    curl -sk --max-time 15 $AUTH "$ONTAP_BASE/cluster/licensing/licenses?name=$L" 2>/dev/null \
      | { $HAVE_JQ && jq -r '.num_records // 0 | if . > 0 then "present" else "ABSENT" end' || cat; } 2>/dev/null
    echo
  done
  echo "-- SVM peering (for SnapMirror) --"
  curl -sk --max-time 20 $AUTH "$ONTAP_BASE/svm/peers?fields=svm.name,peer.svm.name,state" 2>/dev/null \
    | { $HAVE_JQ && jq -r '(.records // []) | if length == 0 then "   none — SnapMirror needs a peer relationship first" else .[] | "   \(.svm.name) -> \(.peer.svm.name)  \(.state)" end' || cat; } 2>/dev/null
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
  echo "     ONTAP_MGMT_LIF=<lif> ONTAP_USER=admin ./tp-pre.sh   (asks for the password)"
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
          || { TP_NFS_WHY=$(tail -n 1 "$TP_UNREAD_LOG" | cut -f2); false; }; } \
     && { TP_RD_QUIET=1 tp_read "the StorageClass list (NFS servers)" "$TP_NFS_DIR/sc" $K get sc -o json \
          || { TP_NFS_WHY=$(tail -n 1 "$TP_UNREAD_LOG" | cut -f2); false; }; }; then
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
        def pin: [ .[]? | select(test("^(nfs)?vers=")) ];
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
# Measured on a lab cluster, 19-aug-2026. A Redis configured with
# `--save "" --appendonly no` held 5000 keys and its volume held no files at
# all. `tp auto` copied it, validated it, cut it over, called the two trees
# `identical` and exited 0: `copied 1 · validated 1 · cut over 1`. Afterwards
# `DBSIZE` was 0.
#
# Nothing in the product could have caught that. Every check we have compares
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
  echo "   unknown: the pod list could not be read ($(tail -n 1 "$TP_UNREAD_LOG" | cut -f2)), so no node was chosen for the kubelet statistics."
fi
rm -f "$TP_RD/tp-podsall.$TP_RUN"
TP_STAT_NODES=""
TP_STAT_NODES_ALL=0
if $HAVE_JQ; then
  TP_STAT_NODES_ALL=$(printf '%s' "$TP_PODS_JSON" | jq -r '
    .items[]?
    | select([(.spec.volumes // [])[] | select(.persistentVolumeClaim)] | length > 0)
    | .spec.nodeName // empty' 2>/dev/null | sort -u | grep -c . || true)
  TP_STAT_NODES=$(printf '%s' "$TP_PODS_JSON" | jq -r '
    .items[]?
    | select([(.spec.volumes // [])[] | select(.persistentVolumeClaim)] | length > 0)
    | .spec.nodeName // empty' 2>/dev/null | sort -u | head -60)
fi

# The array half, on the same terms as section F: only if the credentials are
# already in the environment, or asked for once in section F.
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
# with stderr folded in, `head -1` reports the warning as the answer. Run
# here against a live cluster, the report read
#   may read the kubelet's own volume statistics: Warning: resource ...
# which is neither yes nor no.
echo -n "   may read the kubelet's own volume statistics: "
tp_can_i "the permission to read nodes/proxy" get nodes/proxy
echo "   That read is what gives a used size per claim without entering any"
echo "   container. If it says no, the used sizes below come from the array or"
echo "   not at all — and 'not at all' is printed as CANNOT SAY, never as 0."
if [ "${TP_STAT_NODES_ALL:-0}" -gt 60 ] 2>/dev/null; then
  echo "   NOTE: $TP_STAT_NODES_ALL nodes hold a claim and only the first 60"
  echo "   were asked. Claims on the rest are simply unmeasured, and appear"
  echo "   below as such."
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
    figure it just gave us even ABOUT this claim?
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
    read anywhere in this script — one of them is a password often enough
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
    elif not rows:
        print("   none recognised. That is a real answer only if the engines here")
        print("   are ones we know: this matches on the container image and on the")
        print("   custom resource, so an in-house image serving an in-house")
        print("   database is invisible to it. Ask what each namespace runs.")
    else:
        for namespace, pod, name, claim, evidence, hours, _engine in sorted(rows):
            print("   %-38s %-13s %-24s %s"
                  % (namespace + "/" + pod, name, claim, evidence))
        print()
        print("   What NetApp's own published execution hook does to each of these")
        print("   BEFORE a snapshot is taken (github.com/NetApp/Verda) — which is")
        print("   the shortest statement there is of what each engine holds")
        print("   somewhere other than its volume:")
        for name in sorted(found_engines):
            print("     %s" % name)
            print("       %s" % found_engines[name]["hook"])
        print()
        print("   OUR COPY RUNS NO HOOKS. Where the application is STOPPED first")
        print("   this mostly does not matter: every engine above flushes on a")
        print("   clean shutdown. Where it cannot be stopped — see the operators")
        print("   that refuse zero, at the end of this section — the copy is taken")
        print("   from a live engine, and each line above is what would be missing")
        print("   from it.")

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
        print("     Measured on our own lab, 19-aug-2026: 5000 keys in memory,")
        print("     0 files on the volume, and the migration reported")
        print("     copied 1 / validated 1 / cut over 1 and exited 0. Afterwards")
        print("     DBSIZE was 0. No check we have could have caught it — they all")
        print("     compare the source with the destination, and both were empty.")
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
                print("       in a config file we do not read — the volume is empty.")
            elif spoke:
                print("     %s   persistence is configured in its arguments" % where)
            else:
                print("     %s" % where)
                print("       its arguments say nothing either way: the setting is")
                print("       in a config file inside the image, and reading that")
                print("       means entering the container. ASK, or look at the")
                print("       used size below.")

    # Operator kinds that are stateful and that no published hook covers. Naming
    # them is the honest half of the section: we know something is there and we
    # have no statement about what it keeps off the volume.
    unclassified = sorted(set(operator["kind"] for operator in OPERATORS
                              if operator["kind"] not in ENGINE_BY_KIND))
    if unclassified:
        print()
        print("   Operators here that no published hook covers: %s"
              % ", ".join(unclassified))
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
    # AND IT IS NOT ALWAYS ABOUT THE CLAIM. Measured on a live cluster here,
    # 20-aug-2026, on the csi-hostpath driver:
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

    loud, quiet, block_claims = [], [], []
    for key, measure in sorted(USED.items()):
        claim = CLAIMS.get(key) or {}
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
        else:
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
        print("     the same with the FlexVol it sits in. Measured here on a")
        print("     live cluster: an empty 200Mi claim reported 56.6 GiB used")
        print("     of 115.4 GiB, and so did every other claim on that node.")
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
        print("     Our copy runs none of these. Read the scripts before the")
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
            if not provisioner or source is None or source == destination:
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
    if not said_something:
        print("   nothing to say: every source driver agrees with Trident's")
        print("   fsGroupPolicy, and no pod holding a claim takes its group from")
        print("   its namespace. Migrating into the same namespace, ownership is")
        print("   unaffected.")

    # ── 5. where the copy would be hot ──────────────────────────────────────────
    print()
    print("-- WHERE THE COPY WOULD BE HOT --")
    hot = [operator for operator in OPERATORS
           if operator["strategy"] in ("hold-operator", "needs-agreement")]
    if not OPERATORS:
        print("   no operator owns anything that holds a claim, so every")
        print("   application here stops with a scale to zero and every copy is")
        print("   taken cold. This is the best case and it is common.")
    elif not hot:
        print("   none — every operator found takes its own application down when")
        print("   its custom resource is patched to zero, so every copy can be")
        print("   taken with the engine stopped.")
    else:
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
  TP_K="$K" TP_CTX="$CTX" TP_INV_JSON="$INV_JSON" TP_INV_MD="$INV_MD" \
  TP_NS_FILTER="$NS_FILTER" TP_COUNT_FILES="$TP_COUNT_FILES" TP_READ_TIMEOUT="$TP_READ_TIMEOUT" \
  TP_COUNT_TIMEOUT="${TP_COUNT_TIMEOUT:-60}" TP_COUNT_CAP="${TP_COUNT_CAP:-2000000}" \
  TP_COUNT_MAX_PVCS="${TP_COUNT_MAX_PVCS:-200}" \
  TP_DATA_ENGINES="$TP_DATA_ENGINES" TP_NOT_THE_ENGINE="$TP_NOT_THE_ENGINE" \
  TP_REGISTRY_CRDS="$TP_REGISTRY_CRDS" TP_REFUSES_ZERO="$TP_REFUSES_ZERO" TP_CMO_RULE="$TP_CMO_RULE" \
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

READ_VERBS = ("get", "auth", "version")


def say(msg):
    print(msg, flush=True)


class Forbidden(Exception):
    pass


def kc(args, timeout):
    """The ONLY door to the cluster. A verb that writes does not get through."""
    verb = args[0]
    if verb == "exec":
        ok = (COUNT_FILES and len(args) > 8 and args[-3:-1] == ["sh", "-c"]
              and args[-1].startswith("find "))
        if not ok:
            raise Forbidden("exec is only for the bounded find of --count-files")
    elif verb not in READ_VERBS:
        raise Forbidden("this collector is read-only; refused: %s" % verb)
    try:
        p = subprocess.run([K] + args, stdin=subprocess.DEVNULL,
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
ANNO_KEEP = ("argocd.argoproj.io/", "meta.helm.sh/", "cluster-autoscaler.kubernetes.io/",
             "sidecar.istio.io/", "linkerd.io/", "backup.velero.io/")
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
        ok = (not SECRET_KEY.search(name)) and bool(STORAGE_KEY.search(name))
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
    an = {k: v for k, v in (m.get("annotations") or {}).items() if k.startswith(ANNO_KEEP)}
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
        pv = pick(pol, ("automated", "syncOptions", "retry"))
        if "managedNamespaceMetadata" in pol:
            pv["managedNamespaceMetadata"] = scrub_obj(pol["managedNamespaceMetadata"])
        out["syncPolicy"] = pv
    if "ignoreDifferences" in spec:
        out["ignoreDifferences"] = plain(spec["ignoreDifferences"])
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
    sp = pick(spec, ("description", "sourceNamespaces", "clusterResourceWhitelist", "clusterResourceBlacklist",
                     "namespaceResourceWhitelist", "namespaceResourceBlacklist", "orphanedResources", "syncWindows"))
    sp["sourceRepos"] = [safe_url(x) for x in spec.get("sourceRepos") or []]
    sp["destinations"] = [collections.OrderedDict([("server", safe_url(d.get("server"))), ("name", d.get("name")),
                                                   ("namespace", d.get("namespace"))])
                          for d in spec.get("destinations") or [] if isinstance(d, dict)]
    sp["roles"] = [pick(r, ("name", "description", "policies", "groups")) for r in spec.get("roles") or [] if isinstance(r, dict)]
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
    an = {k: v for k, v in (meta(t).get("annotations") or {}).items() if k.startswith(ANNO_KEEP)}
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
    args = ["auth", "can-i", verb, resource] + (["-A"] if all_ns else [])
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
    ("get nodes/proxy (used bytes, inodes, node disk)", "get", "nodes/proxy", "none"),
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
    ("create pods/exec (only for --count-files)", "create", "pods/exec", None),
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
R["pvc"] = kget("pvc", "persistentvolumeclaims")
R["pv"] = kget("pv", "persistentvolumes", cluster=True)
R["sc"] = kget("storageclasses", "storageclasses.storage.k8s.io", cluster=True)
R["pods"] = kget("pods", "pods")
R["deploy"] = kget("deployments", "deployments.apps")
R["sts"] = kget("statefulsets", "statefulsets.apps")
R["ds"] = kget("daemonsets", "daemonsets.apps")
R["rs"] = kget("replicasets", "replicasets.apps")
R["job"] = kget("jobs", "jobs.batch")
R["cronjob"] = kget("cronjobs", "cronjobs.batch")
R["nodes"] = kget("nodes", "nodes", cluster=True)
R["vsc"] = kget("volumesnapshotclasses", "volumesnapshotclasses.snapshot.storage.k8s.io", cluster=True)
R["csidriver"] = kget("csidrivers", "csidrivers.storage.k8s.io", cluster=True)
R["crd"] = kget("crds", "customresourcedefinitions.apiextensions.k8s.io", cluster=True,
                jsonpath='jsonpath={range .items[*]}{.metadata.name}{"\\t"}{.spec.group}{"\\t"}{.spec.names.kind}{"\\t"}{.spec.versions[*].name}{"\\t"}{.metadata.labels.app\\.kubernetes\\.io/version}{"\\n"}{end}',
                label="get customresourcedefinitions (names only)")
R["csv"] = kget("olm_csv", "clusterserviceversions.operators.coreos.com",
                jsonpath='jsonpath={range .items[*]}{.metadata.namespace}{"\\t"}{.metadata.name}{"\\t"}{.spec.version}{"\\t"}{.status.phase}{"\\t"}{.status.reason}{"\\t"}{.spec.customresourcedefinitions.owned[*].kind}{"\\n"}{end}',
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
R["fx_ks"] = kget("flux_kustomizations", "kustomizations.kustomize.toolkit.fluxcd.io")
R["fx_hr"] = kget("flux_helmreleases", "helmreleases.helm.toolkit.fluxcd.io")
R["fx_git"] = kget("flux_gitrepositories", "gitrepositories.source.toolkit.fluxcd.io")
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
                    ("ReplicaSet", "rs"), ("Job", "job"), ("CronJob", "cronjob")):
    for o in L(rname):
        OBJ[(kind,) + key(o)] = o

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
        rc, out, err = kc(["get", "%s.%s" % (kind, grp), "-n", ns, "-o", "json"], READ_TIMEOUT)
        if rc == 0:
            try:
                found = {meta(i).get("name"): i for i in parse_items(out)}
            except ValueError:
                found = None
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
            break   # ours: the chain ends here, and there is nothing above it to read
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
    # app.kubernetes.io/instance alone is a weak sign: only a hint, and only if Argo exists
    for o in objs:
        if o and labels(o).get("app.kubernetes.io/instance") and R["apps"].ok and R["apps"].items:
            return {"manager": "argocd?", "app": labels(o)["app.kubernetes.io/instance"],
                    "via": "app.kubernetes.io/instance label (weak: Argo CD default tracking)"}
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


def conv_operator(ns, objs):
    """An operator that manages a workload by label and owns it by no ownerReference.
    Confirmed by reading the custom resource it names. -> (cr or None, why unknown or None)"""
    why = None
    for kind, res, namelabel, req in OWN_CONV:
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
    hit = [x for x in csvs if kind in x["owns"]]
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


def owner_of_claim(pvc, ns, name, pods, s_owner, owner_cr, objs_for_git, wl, gaps):
    """The columns that say who manages this claim."""
    def bare(why):
        return why[len("unknown: "):] if why.startswith("unknown: ") else why
    unread = None
    if gaps:
        unread = "could not follow the owner chain: %s" % gaps[0]
    elif s_owner is None and not R["pods"].ok:
        unread = bare(R["pods"].reason)
    elif not pods and s_owner is None:
        unread = "nothing mounts this claim and no StatefulSet template matches it"
    # Our own resource is not an operator that manages the claim: the row is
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

    real = [o for o in objs_for_git if o]
    own_only = len(real) == 1                     # only the claim itself was readable
    g = gitops_of(*real)
    if g["manager"] == "argocd":
        gitops = "argocd:%s%s" % ((g.get("app_namespace") + "/") if g.get("app_namespace") else "", g["app"])
    elif g["manager"] in ("flux-kustomization", "flux-helmrelease"):
        gitops = "%s:%s%s" % (g["manager"], (g.get("app_namespace") + "/") if g.get("app_namespace") else "", g["app"])
    elif g["manager"] == "argocd?":
        gitops = "argocd?:%s (weak: only the app.kubernetes.io/instance label)" % g["app"]
    elif own_only and unread is not None:
        gitops = "unknown: %s" % unread
    else:
        gitops = "none"
    helm = helm_of(real)
    if helm is None:
        helm = ("unknown: %s" % unread) if (own_only and unread is not None) else "none"

    wkind = (wl or "").split("/")[0]
    if cr is not None and supported == "yes":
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
STATS, STATS_ERR = {}, {}
used_by_claim = {}
progress("%s get --raw /api/v1/nodes/<node>/proxy/stats/summary  (%d nodes)" % (K, len(node_names)))
if node_names:
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        for node, data, err in pool.map(node_stats, node_names):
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
if not node_names:
    stats_reason = R["nodes"].reason if not R["nodes"].ok else "unknown: no nodes listed"
    sec("node_stats", "%s get --raw /api/v1/nodes/<node>/proxy/stats/summary" % K, "unknown", stats_reason)
elif STATS and len(STATS) == len(node_names):
    sec("node_stats", "%s get --raw /api/v1/nodes/<node>/proxy/stats/summary" % K, "ok")
elif STATS:
    sec("node_stats", "%s get --raw /api/v1/nodes/<node>/proxy/stats/summary" % K, "ok",
        "partial: %d of %d nodes answered; first error: %s" % (len(STATS), len(node_names), next(iter(STATS_ERR.values()))))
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
                         "version_label": f[4] if len(f) > 4 and f[4] else None})
csvs = []
if R["csv"].ok:
    for line in R["csv"].text.splitlines():
        f = line.split("\t")
        if len(f) >= 4 and f[1] and (len(f) < 5 or f[4] != "Copied"):
            csvs.append({"namespace": f[0], "name": f[1], "version": f[2], "phase": f[3],
                         "owns": f[5].split() if len(f) > 5 else []})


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
        crs = [ln.split("\t") for ln in r.text.splitlines() if ln.strip()] if r.ok else None
        csv_hit = [x for x in csvs if k in x["owns"]]
        if csv_hit:
            ver = "%s %s (OLM %s)" % (csv_hit[0]["name"], csv_hit[0]["version"], csv_hit[0]["phase"])
        elif c["version_label"]:
            ver = c["version_label"] + " (CRD label app.kubernetes.io/version)"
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

# ── 6. PVC rows ─────────────────────────────────────────────────────────────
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
    pods = pod_claims.get((ns, name), [])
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
            if c["group"] not in CORE_GROUPS and (owner_cr is None or (
                    owner_cr["kind"] not in SUP_KINDS and c["kind"] in SUP_KINDS)):
                owner_cr = {"kind": c["kind"], "group": c["group"], "name": c["name"]}
            kinds.append(c["kind"])
        objs_for_git += [pi["last"], p]
    s_owner = None
    if not pods:
        s_owner = sts_for_claim(ns, name)
        if s_owner is not None:
            wl = "StatefulSet/%s (claim of its volumeClaimTemplates; no pod mounts it now)" % meta(s_owner).get("name")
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
    # Ours is excluded by the same kind AND group the operator section uses
    # (TP_OUR_OWN_KIND / TP_OUR_OWN_GROUP, defined once at the top of the script).
    if owner_cr and owner_cr["kind"] not in SUP_KINDS and owner_cr["kind"] != "VirtualMachineInstance" \
            and (owner_cr["kind"], owner_cr["group"]) != OUR_OWN:
        un = unsupported_owners.setdefault("%s.%s" % (owner_cr["kind"], owner_cr["group"]), {"claims": 0, "namespaces": set()})
        un["claims"] += 1
        un["namespaces"].add(ns)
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
    if isinstance(used, (int, float)) and used >= TIB and reasons:
        reasons.append("holds %s used" % human(used))
    driver = pv_driver(pv) or (sc or {}).get("provisioner") or ((pvc.get("metadata") or {}).get("annotations") or {}).get("volume.beta.kubernetes.io/storage-provisioner")
    smb = smb_kind(driver, pv, sc) or smb_kind((sc or {}).get("provisioner"), pv, sc)
    owner = owner_of_claim(pvc, ns, name, pods, s_owner, owner_cr, objs_for_git, wl, gaps)
    row = collections.OrderedDict([
        ("namespace", ns), ("name", name), ("phase", st.get("phase")),
        ("requested_bytes", req if req is not None else "unknown: no storage request"),
        ("capacity_bytes", cap if cap is not None else "unknown: not bound"),
        ("used_bytes", used), ("used_source", used_src),
        ("storage_class", scn or "unknown: none"), ("provisioner", (sc or {}).get("provisioner") or driver or "unknown"),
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
    rows.append(row)


# optional, bounded file counts
def count_files(row):
    pods = [p for p in row["_pods"] if (p.get("status") or {}).get("phase") == "Running"]
    if not pods:
        return "unknown: no running pod mounts it"
    p = pods[0]
    spec = p.get("spec") or {}
    vol = next((v.get("name") for v in spec.get("volumes") or []
                if (v.get("persistentVolumeClaim") or {}).get("claimName") == row["name"]), None)
    for c in spec.get("containers") or []:
        for vm in c.get("volumeMounts") or []:
            if vm.get("name") == vol:
                cmd = "find '%s' -xdev -type f 2>/dev/null | head -n %d | wc -l" % (vm.get("mountPath"), COUNT_CAP)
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
                return {"files": n, "capped": n >= COUNT_CAP, "cap": COUNT_CAP,
                        "method": "find -xdev -type f | head -n %d | wc -l, read-only, in the running pod" % COUNT_CAP}
    return "unknown: the mount path was not found in the pod spec"


if COUNT_FILES:
    todo = sorted(rows, key=lambda r: -(r["used_bytes"] if isinstance(r["used_bytes"], (int, float)) else 0))
    say("   counting files (bounded: %ds and %d files per claim, at most %d claims)" % (COUNT_TIMEOUT, COUNT_CAP, COUNT_MAX))
    for i, r in enumerate(todo):
        if i >= COUNT_MAX:
            r["file_count"] = "unknown: beyond the %d-claim budget of --count-files" % COUNT_MAX
            continue
        say("   [files %d/%d] %s/%s" % (i + 1, min(len(todo), COUNT_MAX), r["namespace"], r["name"]))
        r["file_count"] = count_files(r)
for r in rows:
    r.pop("_pods", None)

# ── 6c. the owner columns of the CSV, and what a person reads about them ────
# The CSV was written by section C with `unknown` in these columns. Here the
# owners are known, so the same file is rewritten with them: the file the
# customer sends back and the JSON say the same thing.
OWNER_COLUMNS = (("operator", "operator"), ("operatorSupported", "operator_supported"),
                 ("olmCsv", "olm_csv"), ("gitops", "gitops"), ("helmRelease", "helm_release"),
                 ("platform", "platform"), ("route", "route"), ("destNameNote", "destination_name_note"))
OUT_CSV = os.environ.get("TP_CSV", "")
CSV_WHY = None
if OUT_CSV and os.path.exists(OUT_CSV):
    try:
        import csv as _csv
        with open(OUT_CSV, newline="") as fh:
            table = list(_csv.reader(fh))
        head = table[0] if table else []
        idx = {c: head.index(c) for c, _ in OWNER_COLUMNS if c in head}
        by_claim = {(r["namespace"], r["name"]): r["owner"] for r in rows}
        if idx and "namespace" in head and "claim" in head:
            ni, ci = head.index("namespace"), head.index("claim")
            for line in table[1:]:
                own = by_claim.get((line[ni], line[ci]))
                if own is None:
                    continue
                for col, k in OWNER_COLUMNS:
                    if col in idx and idx[col] < len(line):
                        line[idx[col]] = own[k]
            tmp = OUT_CSV + ".tmp"
            with open(tmp, "w", newline="") as fh:
                fh.write(",".join(table[0]) + "\n")        # the header stays as section C wrote it
                _csv.writer(fh, quoting=_csv.QUOTE_ALL, lineterminator="\n").writerows(table[1:])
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
    ch, last = chain_of(s)
    cr = next((c for c in ch if c["group"] not in CORE_GROUPS), None)
    git = gitops_of(s)
    if cr:
        manager = "operator: %s.%s/%s" % (cr["kind"], cr["group"], cr["name"])
    elif git["manager"] in ("argocd", "flux-kustomization", "flux-helmrelease"):
        manager = "gitops: %s %s" % (git["manager"], git.get("app", ""))
    elif git["manager"] == "argocd?":
        manager = "probably Argo CD: %s (weak sign)" % git.get("app", "")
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
                             "prune": bool((auto or {}).get("prune")), "sync_options": pol.get("syncOptions") or []}),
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
        ("disk_capacity_bytes", nfs.get("capacityBytes") if st else STATS_ERR.get(nm) or STATS_WHY or "unknown: no node statistics"),
        ("disk_available_bytes", nfs.get("availableBytes") if st else STATS_ERR.get(nm) or STATS_WHY or "unknown: no node statistics"),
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
unknown_sections = [(n, s) for n, s in SECTIONS.items() if s["status"] == "unknown"]
big = [r for r in rows if num(r["requested_bytes"]) and r["requested_bytes"] >= BIG_PVC_BYTES]
big_used = [r for r in rows if num(r["used_bytes"]) and r["used_bytes"] >= BIG_PVC_BYTES]
many_inodes = [r for r in rows if num(r["inodes_used"]) and r["inodes_used"] >= MANY_FILES]
many_found = [r for r in rows if isinstance(r["file_count"], dict) and r["file_count"]["files"] >= MANY_FILES]
combo = [r for r in rows if r["combo_candidate"]]
unk_used = [r for r in rows if not num(r["used_bytes"])]
unk_files = [r for r in rows if not num(r["inodes_used"]) and not isinstance(r["file_count"], dict)]
hot = [n for n in node_rows if num(n.get("requests_cpu_pct")) and (n["requests_cpu_pct"] >= WARN_PCT or (num(n.get("requests_memory_pct")) and n["requests_memory_pct"] >= WARN_PCT))]
over = [n for n in node_rows if num(n.get("requests_cpu_pct")) and (n["requests_cpu_pct"] >= OVER_PCT or (num(n.get("requests_memory_pct")) and n["requests_memory_pct"] >= OVER_PCT))]
ks = next((p for p in perms if p["check"].startswith("get namespaces/kube-system")), {})
kube_system_ok = bool(ksuid)
a_kinds = collections.Counter(k for a in argo_apps for k in set(a["source_kinds"]))
inv["risks"] = collections.OrderedDict([
    ("pvcs", len(rows) if R["pvc"].ok else R["pvc"].reason),
    ("pvcs_requested_over_1_tib", len(big) if R["pvc"].ok else R["pvc"].reason),
    ("pvcs_used_over_1_tib", len(big_used)),
    ("pvcs_used_unknown", len(unk_used)),
    ("pvcs_over_1m_files_by_kubelet_inodes", len(many_inodes)),
    ("pvcs_over_1m_files_by_find", len(many_found)),
    ("pvcs_file_count_unknown", len(unk_files)),
    ("pvcs_combo_candidates", len(combo)),
    ("pvcs_smb", len(smb_rows)),
    ("nodes_over_70_pct_requests", len(hot)), ("nodes_over_80_pct_requests", len(over)),
    ("kube_system_readable", kube_system_ok),
    ("sections_unknown", len(unknown_sections)),
])

json.dump(inv, open(OUT_JSON, "w"), indent=1, default=str)

# ── 15. the summary a person reads ──────────────────────────────────────────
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
    risks.append("%d PVC > 1 TiB requested (%d > 1 TiB used)%s" % (len(big), len(big_used),
                 "; used is unknown for %d claim(s)" % len(unk_used) if unk_used else ""))
    risks.append("%d PVC with more than 1 M files (kubelet inodes: %d; find: %d)%s" % (
        len(set(map(id, many_inodes)) | set(map(id, many_found))), len(many_inodes), len(many_found),
        "; file count unknown for %d claim(s) -- re-run with --count-files" % len(unk_files) if unk_files else ""))
    risks.append("%d PVC candidates for block mode (Combo) -- live-sync may not keep up (heuristic: image, operator, size, not measured)" % len(combo))
    if smb_rows:
        risks.append("%d SMB/CIFS claim(s) -- another route" % len(smb_rows))
if not kube_system_ok:
    risks.append("**No access to kube-system**: %s -- the licence fingerprint cannot be read" % inv["license"]["kube_system_uid"])
if R["apps"].ok:
    risks.append("Argo: %d Applications (%s), %d ApplicationSet, %d app-of-apps, %d automated, %d selfHeal, %d with cascade-delete finalizer" % (
        len(argo_apps), ", ".join("%d %s" % (v, k) for k, v in sorted(a_kinds.items())) or "none",
        len(argo_sets), sum(1 for a in argo_apps if a["is_app_of_apps"]),
        sum(1 for a in argo_apps if a["sync_policy"]["automated"]), sum(1 for a in argo_apps if a["sync_policy"]["self_heal"]),
        sum(1 for a in argo_apps if a["cascade_delete_finalizer"])))
else:
    risks.append("Argo: %s" % R["apps"].say("not installed"))
if R["fx_ks"].ok or R["fx_hr"].ok:
    risks.append("Flux: %d Kustomizations, %d HelmReleases" % (len(fx_ks), len(fx_hr)))
if R["sts"].ok:
    risks.append("%d StatefulSet(s) with volumeClaimTemplates (%s)" % (len(sts_rows), ", ".join(
        "%d %s" % (v, k) for k, v in collections.Counter(s["managed_by"].split(":")[0].split(" ")[0] for s in sts_rows).items()) or "none"))
if isinstance(inv["operators"]["unsupported_owning_claims"], list) and inv["operators"]["unsupported_owning_claims"]:
    risks.append("Operators not supported that own claims: " + ", ".join(
        "%s (%d claims)" % (u["kind"], u["claims"]) for u in inv["operators"]["unsupported_owning_claims"]))
if over or hot:
    risks.append("Node capacity: %d node(s) at or above 80%% and %d at or above 70%% of allocatable (requests)" % (len(over), len(hot)))
if is_os and R["scc"].ok and "anyuid" not in sccs:
    risks.append("OpenShift: SCC anyuid is not available")
if unknown_sections:
    risks.append("%d of %d sections came back unknown (reason per section in the table at the end): %s" % (
        len(unknown_sections), len(SECTIONS), ", ".join(n for n, _ in unknown_sections[:24])
        + (", ..." if len(unknown_sections) > 24 else "")))
for r_ in risks:
    add("- " + r_)
add("")
add("## Cluster")
add("")
add("| Item | Value |\n|---|---|")
add("| kube-system UID (licence fingerprint) | `%s` |" % inv["license"]["kube_system_uid"])
if inv["license"].get("openshift_cluster_id"):
    add("| OpenShift clusterID | `%s` |" % inv["license"]["openshift_cluster_id"])
add("| Kubernetes | %s |" % inv["platform"]["kubernetes_version"])
add("| Platform | %s %s |" % (inv["platform"]["platform"], inv["platform"]["openshift_version"] if osv else ""))
add("| SCC anyuid / hostmount-anyuid / privileged | %s / %s / %s |" % (inv["platform"]["scc_anyuid"], inv["platform"]["scc_hostmount_anyuid"], inv["platform"]["scc_privileged"]))
add("| Trident | %s |" % (inv["trident"]["version"] if inv["trident"]["installed"] is True else
                          ("not installed" if inv["trident"]["installed"] is False else inv["trident"]["installed"])))
add("| Darksite | %s |" % darksite)
add("")
add("## Claims")
add("")
if R["pvc"].ok:
    tot_req = sum(r["requested_bytes"] for r in rows if num(r["requested_bytes"]))
    tot_used = sum(r["used_bytes"] for r in rows if num(r["used_bytes"]))
    add("%d claims, %s requested; used is readable for %d of them (%s)." % (len(rows), human(tot_req), len(rows) - len(unk_used), human(tot_used)))
    add("")
    add("| Claim | Requested | Used | Files (inodes) | Class | Mode | Held by | Combo |\n|---|---|---|---|---|---|---|---|")
    ranked = sorted(rows, key=lambda r: -((r["used_bytes"] if num(r["used_bytes"]) else 0) or (r["requested_bytes"] if num(r["requested_bytes"]) else 0)))
    for r in ranked[:40]:
        fc = r["file_count"]["files"] if isinstance(r["file_count"], dict) else r["inodes_used"]
        add("| %s/%s | %s | %s | %s | %s | %s %s | %s | %s |" % (
            r["namespace"], r["name"], human(r["requested_bytes"]), human(r["used_bytes"]) if num(r["used_bytes"]) else "unknown",
            fc if num(fc) else "unknown", r["storage_class"], ",".join(ACCESS.get(m, m) for m in r["access_modes"]), r["volume_mode"],
            r["workload"], "yes" if r["combo_candidate"] else ""))
    if len(ranked) > 40:
        add("")
        add("(%d more in the raw file)" % (len(ranked) - 40))
else:
    add(R["pvc"].reason)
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
            o = r["owner"]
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
TP_INV_PY
}

sec "G2. FULL INVENTORY — for planning a bulk migration"
INV_JSON="tp-pre-${CTX}-${STAMP}.json"
INV_MD="tp-pre-${CTX}-${STAMP}.md"
TGZ="tp-pre-${CTX}-${STAMP}.tgz"
if command -v python3 >/dev/null 2>&1; then
  tp_inventory || echo "   *** the inventory step failed (rc=$?): send the files that exist anyway ***"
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
  if [ "${TP_NODE_DEBUG:-false}" = true ] && [ "$K" = oc ] && [ -n "$_node" ]; then
    _out=$(timeout 90 oc debug "node/$_node" --quiet -- chroot /host sh -c '
      for m in dm_raid dm_mirror; do
        loaded=no; [ -d "/sys/module/$m" ] && loaded=yes
        present=no
        modinfo "$(printf "%s" "$m" | tr _ -)" >/dev/null 2>&1 && present=yes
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
  echo "   The nodes were not asked."
fi
rm -f "$TP_RD/tp-hpods.$TP_RUN"

if [ -z "$TP_H_PODS" ]; then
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
  TP_H_CAP=20
  TP_H_SAMPLE=$(echo "$TP_H_RUNNING" | head -"$TP_H_CAP")
  TP_H_SAMPLE_N=$(echo "$TP_H_SAMPLE" | grep -c . || echo 0)

  [ "${TP_H_NOT_RUNNING:-0}" -gt 0 ] && {
    echo "   $TP_H_NOT_RUNNING node pod(s) are not Running and were skipped —"
    echo "   reported as unmeasured below, never as unavailable."
  }
  [ "${TP_H_RUNNING_N:-0}" -gt "${TP_H_SAMPLE_N:-0}" ] && {
    echo "   $TP_H_RUNNING_N node(s) run the plugin and are Running; only the"
    echo "   first $TP_H_CAP were queried, to bound this run's time. The rest"
    echo "   are UNMEASURED, not assumed."
  }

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
    if [ "$K" = oc ]; then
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
# Measured on a lab cluster: hostPID: true on the node plugin means its
# usual /host bind mount never happens, so the hostNQN it looks for under
# /host/etc/nvme/hostnqn is really at /etc/nvme/hostnqn. Upstream Trident bug.
# Read-only exec, same class of read as tp_block_mirror_probe.
tp_hostnqn_path_probe() {
  _ns=$1; _pod=$2; _c=$3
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

if [ -z "${TP_H_PODS:-}" ]; then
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
      else
        printf "   %-40s hostPID: true, and /host/etc/nvme/hostnqn exists too -- the convention matches here\n" "$TP_I_NODE"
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
  Run: ./tp-pre.sh --bench --dest-sc <your Trident class>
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
      echo "   Run: ./tp-pre.sh --bench --dest-sc <your Trident class>"
    elif [ -n "$TP_TR" ]; then
      echo "   NOT RUN: --bench needs the destination class. Classes served by Trident here: $TP_TR"
      echo "   Run: ./tp-pre.sh --bench --dest-sc <one of them>"
    else
      echo "   NOT RUN: --bench needs the destination class, and this cluster has no class served by Trident yet."
      echo "   Create the destination backend and its StorageClass first, then run:"
      echo "   ./tp-pre.sh --bench --dest-sc <that class>"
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
      if isinstance(r.get("storage_class"), str) and not r["storage_class"].startswith("unknown")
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
# the report is still being flushed through tee; give it a moment, then bundle
sync; sleep 1
TP_BUNDLE=""
for f in "$OUT" "$CSV" "$INV_JSON" "$INV_MD" $TP_BENCH_FILES; do [ -f "$f" ] && TP_BUNDLE="$TP_BUNDLE $f"; done
# shellcheck disable=SC2086
if tar czf "$TGZ" $TP_BUNDLE 2>/dev/null; then
  echo "  SEND:    $TGZ   ($(du -h "$TGZ" | cut -f1))"
else
  echo "  could not build $TGZ - send the files above one by one"
fi
echo "  and nothing else was written to this machine."
hr

# ============================================================================
# ============================================================================
# The destination design is OURS, and it does not go in the report the
# customer reads. They get the inventory of their own estate; what we would
# build with it is a proposal, and a proposal shown before it is decided
# invites a conversation about our internals instead of about their data.
#
# IT USED TO BE A THIRD FILE, labelled "INTERNAL. Not for the customer." —
# written into the working directory of a machine that is theirs. The label
# was the whole protection, and a label on a file sitting on somebody else's
# disk protects nothing: the moment it is written, they have it. It is
# exactly the kind of control this product exists to argue against, one that
# reads as protection and is not.
#
# So it goes to fd 3, which was saved before stdout was teed into the report:
# it appears on the terminal of whoever is running this, is in neither of the
# two files, and touches no disk. Everything below the marker can be selected
# in one go and pasted into the working notes on our side, which is where the
# destination gets designed — the customer gets the finished plan afterwards,
# not the reasoning that produced it.
if $TP_PRINT_INTERNAL; then
exec 1>&3 2>&3
{
echo
echo "════════ BEGIN INTERNAL — COPY THIS NOW, IT IS NOT ON DISK ══════"
echo "  INTERNAL — the destination we would build"
echo "  NOT for the customer. This is a proposal, not an inventory."
echo "  Printed on this terminal only, and written to no file, because"
echo "  this machine is theirs."
echo "════════════════════════════════════════════════════════════════"
echo
echo "-- Every shape in the estate, and what can serve it --"
if $HAVE_JQ && ! $TP_PVC_ALL_OK; then
  echo "   unknown: the claim list could not be read (see section E), so no shape is given."
elif $HAVE_JQ; then
  jq -r '
    [.items[]? | {
       sc: (.spec.storageClassName // "-"),
       mode: (.spec.volumeMode // "Filesystem"),
       access: (if ((.spec.accessModes // []) | index("ReadWriteMany")) != null
                then "RWX" elif ((.spec.accessModes // []) | index("ReadOnlyMany")) != null
                then "ROX" else "RWO" end)
     }]
    | group_by([.sc, .mode, .access])[]
    | "   \(.[0].sc)  \(.[0].mode)/\(.[0].access)  x\(length)  -> " +
      # The MODE is asked first. Asking about access first said "ontap-nas"
      # for a Block/RWX claim, which is confidently wrong: a NAS class
      # cannot serve a raw device at all, whatever its access mode.
      (if .[0].mode == "Block" and .[0].access == "RWX" then
         "ontap-san, SHARED RAW LUN — confirm it. Rare, and a NAS class cannot serve it"
       elif .[0].mode == "Block" then
         "ontap-san   (a raw device needs a LUN; a NAS class would change its shape)"
       elif .[0].access == "RWX" then
         "ontap-nas   (a shared filesystem; SAN cannot serve it)"
       else
         "ontap-nas or ontap-san   (either serves RWO Filesystem)"
       end)' < "$TP_PVC_ALL"
  echo
  echo "-- Therefore, the destination classes needed --"
  jq -r '
    [.items[]? | {
       sc: (.spec.storageClassName // "-"),
       driver: (if (.spec.volumeMode // "Filesystem") == "Block"
                then "ontap-san"
                elif ((.spec.accessModes // []) | index("ReadWriteMany")) != null
                then "ontap-nas" else "ontap-nas" end),
       bytes: ((.status.capacity.storage // .spec.resources.requests.storage // "0")
               | capture("(?<n>[0-9.]+)(?<u>[A-Za-z]*)")
               | (.n | tonumber) * (
                   if .u == "Ki" then 1024 elif .u == "Mi" then 1048576
                   elif .u == "Gi" then 1073741824 elif .u == "Ti" then 1099511627776
                   else 1 end))
     }]
    | group_by([.sc, .driver])[]
    | "   from \(.[0].sc)  ->  one \(.[0].driver) class"
      + "   (\(length) claims, \((map(.bytes) | add) / 1073741824 | floor) GiB)"' < "$TP_PVC_ALL"
  echo
  echo "   One destination class per (source class, driver) pair. That is what"
  echo "   --sc-map expresses, and it is why they cannot be collapsed: a"
  echo "   namespace holding both shapes needs both, mapped separately."
  # An ontap-nas destination is NFS. Where a claim comes from block or SAN, or
  # is a plain RWO volume, the table above sends it there, and the run refuses
  # a destination whose NFSv4 id-mapping turns root into nobody. Said once.
  if jq -e '[.items[]? | select((.spec.volumeMode // "Filesystem") != "Block")] | length > 0' < "$TP_PVC_ALL" >/dev/null 2>&1; then
    echo
    echo "   Before an ontap-nas class takes these claims, check its NFSv4 id-mapping."
    echo "   If the nodes and the SVM use a different id domain, the run refuses and"
    echo "   says \"root is written as 0 and read back as 99 (nobody)\". Nothing is"
    echo "   stopped or copied, so it is not dangerous, but the migration does not start."
    echo "   Check: nfsidmap -d on a node must print the v4-id-domain of the SVM"
    echo "   (vserver nfs show -vserver <svm> -fields v4-id-domain). Or mount the class"
    echo "   with NFSv3. An ontap-san class with xfs avoids it, if they have or create"
    echo "   a SAN backend."
  fi
fi
echo
echo "-- Block-mirror engine, per node (raw, ours only) --"
echo "   Section H already told the customer yes/no/unknown. This is WHICH"
echo "   engine, re-read fresh rather than cached, because a name kept in a"
echo "   variable from section H is a name one accidental echo away from"
echo "   the customer's file — recomputed here instead, same as every other"
echo "   line in this block."
if [ -n "${TP_H_NS:-}" ] && [ -n "${TP_H_SAMPLE:-}" ]; then
  while IFS=$'\t' read -r TP_HI_POD TP_HI_NODE TP_HI_PHASE; do
    [ -n "$TP_HI_POD" ] || continue
    TP_HI_RAW=$(tp_block_mirror_probe "$TP_H_NS" "$TP_HI_POD" trident-main)
    echo "   $TP_HI_NODE"
    if [ -n "$TP_HI_RAW" ]; then
      echo "$TP_HI_RAW" | sed 's/^/     /'
    else
      echo "     (no answer from the node pod)"
    fi
  done <<TP_HI_LOOP
$TP_H_SAMPLE
TP_HI_LOOP
else
  echo "   not checked in this run — section H found no Trident node pod to"
  echo "   ask (Trident not installed, or its node plugin not up)."
fi
echo
echo "-- Prefixes already in use (the new one must not collide) --"
TP_PFX=""; TP_PFX_BAD=""
if tp_read "the TridentBackendConfig list (prefixes)" "$TP_RD/tp-pfx1.$TP_RUN" $K get tbc -n trident -o jsonpath='{range .items[*]}{.spec.storagePrefix}{"\n"}{end}'; then
  TP_PFX=$(cat "$TP_RD/tp-pfx1.$TP_RUN")
elif [ $? -eq 1 ]; then
  TP_PFX_BAD="the TridentBackendConfig list"
fi
if tp_read "the tridentctl backend list (prefixes)" "$TP_RD/tp-pfx2.$TP_RUN" $K exec -n trident deploy/trident-controller -c trident-main -- tridentctl get backend -o json; then
  if $HAVE_JQ; then
    TP_PFX="$TP_PFX"$'\n'"$(jq -r '.items[]? | select((.config.storagePrefix|type) == "string") | .config.storagePrefix' < "$TP_RD/tp-pfx2.$TP_RUN" 2>/dev/null)"
  fi
elif [ $? -eq 1 ]; then
  TP_PFX_BAD="${TP_PFX_BAD:+$TP_PFX_BAD and }the tridentctl backend list"
fi
rm -f "$TP_RD/tp-pfx1.$TP_RUN" "$TP_RD/tp-pfx2.$TP_RUN"
TP_PFX=$(printf '%s\n' "$TP_PFX" | sed '/^[[:space:]]*$/d' | sort -u)
if [ -n "$TP_PFX" ]; then echo "$TP_PFX" | sed 's/^/   /'; fi
if [ -n "$TP_PFX_BAD" ]; then
  echo "   unknown: $TP_PFX_BAD could not be read, so the prefixes listed above may be incomplete."
elif [ -z "$TP_PFX" ]; then
  echo "   (none set; Trident's default applies)"
fi
echo
cat <<'DRAFT'
-- The drafts --

   # One TridentBackendConfig per DRIVER above, not per source class.
   apiVersion: trident.netapp.io/v1
   kind: TridentBackendConfig
   metadata: {name: backend-nas-new, namespace: trident}
   spec:
     version: 1
     backendName: nas-new
     storageDriverName: ontap-nas          # ontap-san where the table says so
     managementLIF: <dest-mgmt-lif>
     dataLIF: <dest-data-lif>
     svm: <dest-svm>
     storagePrefix: <new-prefix>_
     credentials: {name: <secret-name>}
   ---
   # One StorageClass per (source class, driver) pair, so --sc-map is
   # one-to-one and a mixed namespace can send its shapes to different
   # destinations.
   apiVersion: storage.k8s.io/v1
   kind: StorageClass
   metadata: {name: sc-nas-new}
   provisioner: csi.trident.netapp.io
   parameters: {backendType: ontap-nas}
   reclaimPolicy: Retain                   # Retain, not Delete: the way back
   allowVolumeExpansion: true
DRAFT
echo "════════ END INTERNAL — nothing above this was written down ═════"
}
fi
if [ -n "$TP_RD_DIR" ]; then rm -rf "$TP_RD_DIR"; fi
