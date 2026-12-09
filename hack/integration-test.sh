#!/usr/bin/env bash
#
# Seeding and booting a machine end to end, on a real cluster.
#
# A rendering test cannot tell whether the copy that filled a volume preserved a
# file capability, whether an operating system actually starts on it, whether a
# shell lands in the machine or in the chart's image, or whether deleting the pod
# shuts the machine down or kills it. Those are the assertions here, and they are
# the only ones that can fail in a way the unit tests would not notice.
#
# An oci source is fetched by the chart's own image from a registry, so the test
# runs one inside the cluster and pushes to it through a port forward. `kind
# load` puts an image where containerd can see it and where a registry client in
# a pod cannot, so it is no longer enough on its own - it is kept only for the
# release that exercises the upgrade from the previous chart revision, which
# still runs an oci source as a container image.
#
# privileged mode throughout: a kind node is itself a container, so user
# namespaces nested inside one are unreliable and would make this test flaky for
# reasons that have nothing to do with what it is testing.
#
# Nearly every command below is single-quoted on purpose: it is expanded by a
# shell in another container - the machine's own, usually - not by this one.
# shellcheck disable=SC2016
set -o errexit
set -o nounset
set -o pipefail

# shellcheck source=hack/lib-kind-image.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib-kind-image.sh"

CLUSTER="${CLUSTER:-stateful-pods-test}"
CONTEXT="kind-${CLUSTER}"
# A namespace per run, so that a volume seeded by an earlier run - from an
# earlier source image - can never be what this run boots. Seeding happens once
# per volume by design, so reusing one would test the previous run's machine.
NAMESPACE="${NAMESPACE:-stateful-pods-it-$(date +%s)}"
CHART="${CHART:-charts/stateful-pods}"
SHIM_IMAGE="${SHIM_IMAGE:-stateful-pods-shim:dev}"
SOURCE_IMAGE="${SOURCE_IMAGE:-stateful-pods-test-source:integration}"
ALPINE_SOURCE_IMAGE="${ALPINE_SOURCE_IMAGE:-stateful-pods-test-alpine:integration}"
REGISTRY_IMAGE="${REGISTRY_IMAGE:-registry:2}"
# The proxy a machine with an egress policy runs beside itself. Read from the
# chart rather than named here, so that what the suite exercises is the image the
# chart actually pins, and loaded onto the node under a tag because `kind load`
# takes one.
ENVOY_SOURCE="${ENVOY_SOURCE:-$(sed -n 's|^  image: \(docker\.io/envoyproxy/envoy@sha256:.*\)$|\1|p' charts/stateful-pods/values.yaml)}"
ENVOY_IMAGE="${ENVOY_IMAGE:-stateful-pods-test-envoy:integration}"
KEEP_CLUSTER="${KEEP_CLUSTER:-0}"

# The chart revision to upgrade from, for the one assertion that is about the
# migration rather than about the chart: that the per-machine ConfigMap the
# previous revision rendered disappears without touching a seeded volume. It
# skips itself once that revision no longer renders one, which is what it should
# do after this change has been on the default branch for a release.
PREVIOUS_CHART_REF="${PREVIOUS_CHART_REF:-origin/main}"

# Where the pod fetches an oci source from. An in-cluster Service name, because
# a registry client inside a pod cannot read the node's image store: `kind load`
# puts an image exactly where crane cannot see it. The name ends in `.local`, so
# go-containerregistry speaks plain HTTP to it and neither the chart nor this
# test needs a certificate or an insecure-registry option.
REGISTRY_IN_CLUSTER="registry.${NAMESPACE}.svc.cluster.local:5000"
# The same registry seen from this host, through a port forward. A registry
# stores by repository path and not by the host it was reached on, so an image
# pushed here is the image pulled there.
REGISTRY_LOCAL="localhost:${REGISTRY_PORT:-5000}"
PORT_FORWARD_PID=""
PREVIOUS_CHART_WORKTREE=""
# A copy of the chart whose catalog points at this cluster's registry, so that a
# preset resolves to something the cluster can actually pull.
PRESET_CHART_DIR=""

# An lxc template has to be fetched over HTTPS, which the chart enforces. Point
# these at a reachable template to exercise that path; without them the lxc
# assertions are skipped rather than silently passed.
#
# The URL may contain {arch}, which is replaced with the cluster node's own
# architecture. A rootfs built for another one seeds perfectly and then cannot be
# executed, so a single fixed URL passes on the machine it was chosen on and
# crash-loops everywhere else.
#
# It may also contain {build}, which is replaced with the newest build directory
# the publisher is currently serving. Use it: linuxcontainers.org keeps a
# fortnight of builds and deletes the rest, so a URL naming one build stops
# resolving on a schedule nothing in this repository controls.
#
# Leave the checksum empty to take it from the publisher's SHA256SUMS beside the
# tarball, which is what a user would do and what makes one URL work for every
# architecture. The chart still verifies it; this only decides what it is checked
# against.
TEMPLATE_URL="${TEMPLATE_URL:-}"
TEMPLATE_SHA256="${TEMPLATE_SHA256:-}"

pass() { printf 'ok   - %s\n' "$1"; }
fail() { printf 'FAIL - %s\n' "$1" >&2; exit 1; }
skip() { printf 'skip - %s\n' "$1"; }
step() { printf '\n==> %s\n' "$1"; }

# check <description> <command...>
check() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then pass "$desc"; else fail "$desc"; fi
}

kc() { kubectl --context "$CONTEXT" --namespace "$NAMESPACE" "$@"; }

# on_a_terminal <shell command>
# Runs a command with its standard streams on a real pseudo-terminal.
#
# Needed because `kubectl exec --tty` from a non-interactive shell is not a test
# of anything: kubectl notices that its own stdin is not a terminal, warns, and
# carries on without one - so the assertion would pass against a machine that
# cannot hand out a terminal at all. That is exactly how a machine nobody could
# open a shell in reached a release.
#
# `script` is the portable way to get one, and its two implementations disagree
# about everything: util-linux, which the CI runner has, takes the command
# through --command and needs --return to pass its exit status on - without
# --return the status is script's own and a failed exec looks like a pass. The
# BSD one macOS ships takes the command as trailing arguments, returns the
# child's status already, and understands no long option at all, not even
# --version. Hence the short flag here, which is the one place in this repository
# that has to use one. A developer reproducing a failure locally runs the second.
#
# Standard input comes from /dev/null. The terminal being asked for is the one
# script makes for the child; script's own input is not it, and the BSD one
# refuses to start at all when what it inherits is a socket rather than a
# terminal or a file - which is what it inherits from a CI runner or from an
# editor's terminal. The child reads end-of-file immediately, which is right for
# a command that is not meant to be typed at.
on_a_terminal() {
  if script --version 2>/dev/null | grep --quiet util-linux; then
    script --quiet --return --command "$1" /dev/null < /dev/null
  else
    script -q /dev/null /bin/sh -c "$1" < /dev/null
  fi
}

# assert_terminal <pod> <description>
# That a shell can be opened in the machine with a terminal, which is what
# `kubectl machine shell` does and what every interactive use of a machine needs.
#
# The output is matched rather than the exit status, because the runtime refuses
# this exec before the command runs: the message comes back over the terminal and
# the status the pipeline sees is script's. A machine whose pseudo-terminal
# multiplexer is unreachable fails here with "open /dev/ptmx: no such file or
# directory" while every other exec in this file keeps passing.
assert_terminal() {
  local pod="$1" desc="$2" output
  command -v script >/dev/null 2>&1 \
    || fail "this suite needs script(1) to ask for a terminal; without it $desc would pass unproven"
  # Carriage returns are stripped because a terminal ends its lines with them.
  # What is not stripped is the terminal's own echo of the end-of-file the child
  # reads straight away, which arrives as the two characters a terminal renders a
  # control character as and can therefore precede the machine's answer on the
  # same line. Hence the unanchored match below.
  output="$(on_a_terminal \
    "kubectl --context $CONTEXT --namespace $NAMESPACE exec --stdin --tty $pod --container guest -- tty" \
    2>&1 | tr -d '\r' || true)"
  # The name of a terminal in the machine's own instance. Matched rather than
  # merely requiring success, because the message a machine without a reachable
  # multiplexer comes back with names /dev/ptmx, which this pattern does not
  # accept - so the two outcomes cannot be confused.
  if grep --quiet --extended-regexp '/dev/pts/[0-9]+' <<< "$output"; then
    pass "$desc"
  else
    fail "$desc - the shell reported ${output:-nothing}"
  fi
}

# The release a preset publishes under, which is also its rolling tag. Read out
# of the catalog rather than derived: the package, the preset name and the
# upstream's own name for the distribution are three different strings, and this
# is the one file that relates them.
preset_release() {
  local want="$1" name release
  while IFS=';' read -r name _ release _ _ || [[ -n "$name" ]]; do
    if [[ "$name" == "$want" ]]; then
      printf '%s\n' "$release"
      return 0
    fi
  done < images/presets/presets.list
  return 0
}

# wait_ready <pod>
# A StatefulSet recreates a pod that was deleted, but not in the same instant.
# `kubectl wait` landing in that gap fails with NotFound rather than waiting, so
# the pod is waited into existence first and only then waited on.
#
# The same helper is in hack/seccomp-test.sh, on purpose: each script stands on
# its own and is run on its own, and a shared file between two suites that build
# different clusters would be a third thing to keep in step with both.
wait_ready() {
  local pod="$1"
  for _ in $(seq 1 60); do
    kc get "pod/$pod" >/dev/null 2>&1 && break
    sleep 2
  done
  kc wait --for=condition=Ready "pod/$pod" --timeout=300s >/dev/null
}

# assert_default_filter <pod>
# The steps that run before the guest declare the runtime's default syscall
# filter, and a pod that is Ready is a pod whose preparation steps succeeded
# under it. Asserted on every source kind, because what they do differs: one
# unpacks a flattened image fetched over HTTPS from a registry, the other a
# template tarball fetched over HTTPS from a web server.
#
# The count is spelled out rather than derived, so that a step added without a
# filter fails here rather than being counted as one of the ones that have one.
assert_default_filter() {
  local pod="$1" filters
  filters="$(kc get pod "$pod" --output \
    "jsonpath={.spec.initContainers[*].securityContext.seccompProfile.type}")"
  if [[ "$filters" == "RuntimeDefault RuntimeDefault RuntimeDefault RuntimeDefault" ]]; then
    pass "$pod: every preparation step ran under the runtime's default filter"
  else
    fail "$pod: the preparation steps declared '${filters:-nothing}'"
  fi
}

on_exit() {
  local code=$?
  if [[ "$code" -ne 0 ]]; then
    echo "--- pods ---" >&2
    kc get pods >&2 2>&1 || true
    for container in seed prepare provision; do
      echo "--- $container logs ---" >&2
      # Not the Jobs: their pods carry the machine label too, and asking them for
      # a container they do not have buries the logs that matter in errors.
      kc logs --selector 'stateful-pods.io/machine,!batch.kubernetes.io/job-name' \
        --container "$container" --tail 40 >&2 2>&1 || true
    done
    echo "--- the jobs that run a machine's own script ---" >&2
    kc logs --selector 'stateful-pods.io/machine,batch.kubernetes.io/job-name' --tail 40 >&2 2>&1 || true
    echo "--- the egress proxies ---" >&2
    kc logs --selector 'stateful-pods.io/machine,!batch.kubernetes.io/job-name' \
      --container envoy --tail 40 >&2 2>&1 || true
  fi
  if [[ -n "$PORT_FORWARD_PID" ]]; then
    kill "$PORT_FORWARD_PID" 2>/dev/null || true
  fi
  if [[ -n "$PREVIOUS_CHART_WORKTREE" ]]; then
    git worktree remove --force "$PREVIOUS_CHART_WORKTREE" >/dev/null 2>&1 || true
  fi
  if [[ -n "$PRESET_CHART_DIR" ]]; then
    rm -rf "$PRESET_CHART_DIR" 2>/dev/null || true
  fi
  if [[ "$KEEP_CLUSTER" == "1" ]]; then
    echo "cluster $CLUSTER kept; this run's namespace is $NAMESPACE"
    echo "remove the run with: kubectl --context $CONTEXT delete namespace $NAMESPACE"
    echo "remove the cluster with: kind delete cluster --name $CLUSTER"
  else
    kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
  fi
  exit "$code"
}
trap on_exit EXIT

step "building the images"
docker build --tag "$SHIM_IMAGE" --file images/shim/Containerfile images/shim >/dev/null
docker build --tag "$SOURCE_IMAGE" --file test/integration/Containerfile.source test/integration >/dev/null
docker build --tag "$ALPINE_SOURCE_IMAGE" --file test/integration/Containerfile.alpine-source \
  test/integration >/dev/null
docker pull --quiet "$REGISTRY_IMAGE" >/dev/null
[[ -n "$ENVOY_SOURCE" ]] \
  || fail "could not read the proxy image out of the chart's values; the egress assertions would prove nothing"
docker pull --quiet "$ENVOY_SOURCE" >/dev/null
docker tag "$ENVOY_SOURCE" "$ENVOY_IMAGE"

step "creating the cluster $CLUSTER"
existing_clusters="$(kind get clusters 2>/dev/null || true)"
if ! grep --quiet --line-regexp "$CLUSTER" <<< "$existing_clusters"; then
  kind create cluster --name "$CLUSTER" --wait 120s
fi
node_platform="$(kubectl --context "$CONTEXT" get nodes \
  --output 'jsonpath={.items[0].status.nodeInfo.operatingSystem}/{.items[0].status.nodeInfo.architecture}')"
kind load docker-image "$SHIM_IMAGE" --name "$CLUSTER"
load_pulled_kind_image "$CLUSTER" "$node_platform" "$REGISTRY_IMAGE"
load_pulled_kind_image "$CLUSTER" "$node_platform" "$ENVOY_IMAGE"
# The source image is loaded onto the node as well, for the upgrade assertion
# alone: the previous chart revision runs an oci source as a container image, so
# that release needs it where the kubelet looks. Every other release fetches it
# from the registry below, which is the only place the current chart looks.
kind load docker-image "$SOURCE_IMAGE" --name "$CLUSTER"
kubectl --context "$CONTEXT" create namespace "$NAMESPACE" --dry-run=client --output yaml \
  | kubectl --context "$CONTEXT" apply --filename - >/dev/null

step "starting a registry the pod can reach"
# The manifest names the default; kind loaded whatever REGISTRY_IMAGE names, so
# the two are kept in step here rather than drifting in two places.
sed "s|image: registry:2$|image: $REGISTRY_IMAGE|" test/integration/registry.yaml \
  | kc apply --filename - >/dev/null
kc rollout status deployment/registry --timeout=180s >/dev/null
kubectl --context "$CONTEXT" --namespace "$NAMESPACE" \
  port-forward service/registry "${REGISTRY_PORT:-5000}:5000" >/dev/null 2>&1 &
PORT_FORWARD_PID=$!
registry_reachable=0
for _ in $(seq 1 30); do
  if curl --silent --show-error --fail "http://$REGISTRY_LOCAL/v2/" >/dev/null 2>&1; then
    registry_reachable=1
    break
  fi
  sleep 1
done
[[ "$registry_reachable" -eq 1 ]] || fail "the in-cluster registry never became reachable"
pass "the in-cluster registry is reachable through a port forward"

SOURCE_REFERENCE="$REGISTRY_IN_CLUSTER/${SOURCE_IMAGE}"
ALPINE_SOURCE_REFERENCE="$REGISTRY_IN_CLUSTER/${ALPINE_SOURCE_IMAGE}"
step "pushing the source images to it"
docker tag "$SOURCE_IMAGE" "$REGISTRY_LOCAL/${SOURCE_IMAGE}"
docker tag "$ALPINE_SOURCE_IMAGE" "$REGISTRY_LOCAL/${ALPINE_SOURCE_IMAGE}"
docker push --quiet "$REGISTRY_LOCAL/${SOURCE_IMAGE}" >/dev/null
docker push --quiet "$REGISTRY_LOCAL/${ALPINE_SOURCE_IMAGE}" >/dev/null

# ---------------------------------------------------------------- oci source ---
step "installing a machine with an oci source"
helm --kube-context "$CONTEXT" upgrade --install oci "$CHART" \
  --namespace "$NAMESPACE" \
  --values test/integration/oci.yaml \
  --set "shim.image=$SHIM_IMAGE" \
  --set "machines.web.source.reference=$SOURCE_REFERENCE" \
  --wait --timeout 5m >/dev/null
wait_ready oci-web-0

assert_default_filter oci-web-0

step "asserting the machine's source is nowhere in its pod"
images="$(kc get pod oci-web-0 --output \
  "jsonpath={.spec.initContainers[*].image} {.spec.containers[*].image}")"
if grep --quiet -- "$SOURCE_REFERENCE" <<< "$images"; then
  fail "a container in the pod runs the machine's source: $images"
else
  pass "no container in the pod runs the machine's source"
fi
check "the release renders no ConfigMap of scripts" \
  bash -c "! kubectl --context '$CONTEXT' --namespace '$NAMESPACE' get configmap oci-web"

# --------------------------------------------------------- the declared ports ---
step "asserting the ports the machine declares"
# What a rendering test already covers is that the fields appear in the manifest.
# What only a cluster covers is that the API server accepts them - a port name it
# refuses, or a repeated number and protocol, surfaces as a StatefulSet that
# renders cleanly and never creates a pod, and this machine has a pod.
container_ports="$(kc get pod oci-web-0 --output \
  "jsonpath={range .spec.containers[0].ports[*]}{.name}/{.containerPort}/{.protocol} {end}")"
if [[ "$container_ports" == "dns-tcp/53/TCP dns-udp/53/UDP ssh/22/TCP " ]]; then
  pass "the guest container carries every declared port, in a stable order"
else
  fail "the guest container declares '${container_ports:-nothing}'"
fi

service_ports="$(kc get service oci-web --output \
  "jsonpath={range .spec.ports[*]}{.name}/{.port}/{.targetPort}/{.protocol} {end}")"
if [[ "$service_ports" == "dns-tcp/53/53/TCP dns-udp/53/53/UDP ssh/22/22/TCP " ]]; then
  pass "the headless Service publishes every declared port under its own name"
else
  fail "the Service declares '${service_ports:-nothing}'"
fi

# The preparation steps are not where a machine's services live, and a port
# list on one would be a claim about a container that has already exited.
for step_container in 0 1 2 3; do
  if [[ -n "$(kc get pod oci-web-0 --output \
      "jsonpath={.spec.initContainers[$step_container].ports}")" ]]; then
    fail "preparation step $step_container carries a port list"
  fi
done
pass "no preparation step carries a port list"

step "asserting the ingress posture the machine asked for"
check "the machine renders a NetworkPolicy of its own" kc get networkpolicy oci-web
policy_types="$(kc get networkpolicy oci-web --output "jsonpath={.spec.policyTypes[*]}")"
if [[ "$policy_types" == "Ingress" ]]; then
  pass "the policy governs inbound traffic only, so the machine keeps its resolver"
else
  fail "the policy governs '${policy_types:-nothing}'"
fi
admitted="$(kc get networkpolicy oci-web --output \
  "jsonpath={range .spec.ingress[0].ports[*]}{.port}/{.protocol} {end}")"
if [[ "$admitted" == "53/TCP 53/UDP 22/TCP " ]]; then
  pass "the policy admits exactly the declared ports"
else
  fail "the policy admits '${admitted:-nothing}'"
fi
# The machine is Ready, and it got there under the policy above. That is the
# assertion worth making on kind: kindnet enforces no NetworkPolicy, so nothing
# here proves traffic is restricted - only that asking for the posture does not
# stop a machine booting, and that the readiness probe, which runs through the
# container runtime rather than over the network, is untouched by it.
pass "a machine that admits only its declared ports still becomes ready"

step "asserting the oci machine's volume"
# After the root change this lands inside the machine, not in the chart's image.
guest() { kc exec oci-web-0 --container guest -- "$@"; }

# The machine has booted, so its root is the volume: what was at /mnt/rootfs
# before the root change is at / now. That the copy left no device nodes and no
# kernel filesystem contents is a property of the volume before it is mounted as
# a root, and is asserted by the shell suite against the real archiver; here the
# same paths are legitimately occupied by the mounts the machine needs.
check "the volume carries a seeding record" guest test -f /.stateful-pods/provisioned
marker="$(guest cat /.stateful-pods/provisioned)"
check "the record names the source kind" \
  bash -c "echo '$marker' | jq -e '.source.kind == \"oci\"'"
check "the record names the machine it was seeded for" \
  bash -c "echo '$marker' | jq -e '.machine.name == \"web\" and .machine.release == \"oci\"'"
check "the source image's content is on the volume" guest test -f /etc/sp-source-marker
check "the machine identity was not inherited from the image" \
  guest sh -c 'test -s /etc/machine-id'

caps="$(guest /usr/sbin/getcap /usr/local/bin/sp-probe 2>/dev/null || true)"
if [[ "$caps" == *cap_net_raw* ]]; then
  pass "the file capability survived the copy"
else
  fail "security.capability was lost in the copy: got '${caps:-nothing}'"
fi

# The container runtime used to pick the right variant of a multi-architecture
# image invisibly. The chart makes that choice itself now, and getting it wrong
# seeds a rootfs that unpacks perfectly and cannot execute its own init - a
# failure that surfaces at boot, far from its cause.
node_architecture="$(kubectl --context "$CONTEXT" get nodes \
  --output "jsonpath={.items[0].status.nodeInfo.architecture}")"
case "$node_architecture" in
  amd64) expected_elf_machine="3e" ;;
  arm64) expected_elf_machine="b7" ;;
  *)     expected_elf_machine="" ;;
esac
if [[ -z "$expected_elf_machine" ]]; then
  skip "the architecture assertion: no ELF machine is claimed for $node_architecture"
else
  # Byte 18 of an ELF header is e_machine, which is what an operating system
  # built for the wrong architecture gets wrong.
  elf_machine="$(guest od -An -t x1 -j 18 -N 1 /bin/true | tr -d ' \n')"
  if [[ "$elf_machine" == "$expected_elf_machine" ]]; then
    pass "the seeded root filesystem is built for the node's own $node_architecture"
  else
    fail "the volume holds binaries for ELF machine 0x$elf_machine, but the node is $node_architecture"
  fi
fi

# ------------------------------------------------------------------- booting ---
step "asserting the machine actually booted"
check "the machine's own init is process 1" \
  guest sh -c '[ "$(cat /proc/1/comm)" != "boot.sh" ] && [ "$(cat /proc/1/comm)" != "bash" ]'
check "a shell in the machine is the machine's own" guest test -f /etc/sp-source-marker
check "the machine's root is the volume, not the chart's image" guest test ! -d /mnt/rootfs
check "the filesystems an init expects are mounted" guest sh -c 'grep -q " /proc " /proc/mounts && grep -q " /sys " /proc/mounts'
# /proc/mounts is "<device> <mountpoint> <type> <options>", so the type comes
# after the path. A read-only hierarchy is what the pod already has and what a
# guest's init cannot use.
check "the control group hierarchy is writable" \
  guest sh -c 'awk "\$2 == \"/sys/fs/cgroup\" && \$3 == \"cgroup2\" && \$4 ~ /^rw,/ {found=1} END {exit !found}" /proc/mounts'
check "the kernel filesystem the guest must not write to is read-only" \
  guest sh -c 'awk "\$2 == \"/sys\" && \$4 ~ /^ro,/ {found=1} END {exit !found}" /proc/mounts'
check "the device nodes are usable" guest sh -c 'echo probe > /dev/null'
check "the machine knows it is in a container" guest sh -c 'tr "\0" "\n" < /proc/1/environ | grep -qx "container=lxc"'
assert_terminal oci-web-0 \
  "a shell opened in the machine with a terminal gets one, from the machine's own instance"

step "asserting the machine holds the capability set its mode names, and nothing beyond it"
# The bounding set of the machine's own init. Nothing inside the machine can
# exceed it, so this is a statement about every process the machine will ever run
# and not about the shell this exec started. `capsh` is in the source image
# because it installs libcap2-bin for the file-capability assertion above, and it
# is called by path for the same reason `getcap` is.
# Both substitutions end in `|| true` so that a failure here is reported by the
# check below rather than ending the run with errexit and no message at all.
bounding="$(guest sh -c 'awk "/^CapBnd:/ {print \$2}" /proc/1/status' | tr -d '\r' || true)"
granted="$(guest /usr/sbin/capsh --decode="$bounding" | sed 's/^[^=]*=//' | tr ',' '\n' | tr -d '\r' || true)"
[[ -n "$granted" ]] \
  || fail "could not read the machine's bounding capability set (CapBnd was '${bounding:-nothing}')"

held() { grep --quiet --line-regexp --fixed-strings "$1" <<< "$granted"; }

# What the mode is defined by granting. Without these an operating system does
# not run: SYS_ADMIN is the mount and the root change, and the rest are what a
# daemon dropping privilege or binding a low port needs.
for capability in cap_sys_admin cap_chown cap_setuid cap_setgid cap_mknod cap_net_bind_service; do
  if held "$capability"; then
    pass "the machine holds $capability, which the mode names"
  else
    fail "the machine does not hold $capability, so the mode's set is too narrow to run an operating system"
  fi
done

# What the mode is defined by *not* granting, and what each would let a machine
# do. The first five are the ones the reference implementation has always refused
# a privileged container; the last two are the escape primitives the syscall
# filter in profiles/ exists to close, and they are absent permanently.
assert_given_up() {
  if held "$1"; then
    fail "the machine holds $1, so it can still $2 - which this mode gives up"
  else
    pass "the machine cannot $2: $1 is not in its bounding set"
  fi
}
assert_given_up cap_sys_module "load or unload a kernel module"
assert_given_up cap_sys_rawio "perform raw I/O"
assert_given_up cap_sys_time "set the node's clock"
assert_given_up cap_mac_admin "alter the node's mandatory access control"
assert_given_up cap_mac_override "override the node's mandatory access control"
assert_given_up cap_dac_read_search "reach a file outside its root by handle"
assert_given_up cap_sys_boot "replace the running kernel"

step "asserting the machine cannot reach the node's own devices"
# The sharpest form of what the mode gave up. A machine still holds CAP_MKNOD, so
# it creates the node for one of the node's block devices exactly as before - and
# opening it is what the device cgroup now refuses. Under the blanket privileged
# flag the same two commands read the node's disk.
check "no block device of the node's is present in the machine" \
  guest sh -c '! ls -l /dev | grep -q "^b"'
# The node is made in /dev, which the mount plan mounts without nodev. On a nodev
# filesystem - /tmp and /run, in this machine - the open fails whatever the device
# cgroup allows, so probing there would hold under the old posture too and prove
# nothing about this one. Asserted rather than assumed, because the mount plan
# could change.
check "the machine's /dev is not mounted nodev, so the probe below means what it says" \
  guest sh -c 'awk "\$2 == \"/dev\" && \$4 ~ /nodev/ {found=1} END {exit found}" /proc/mounts'
# The two refusals are told apart by their errno, and only one of them is this
# mode's doing: nodev gives EACCES, "Permission denied"; the device cgroup gives
# EPERM, "Operation not permitted". Matching the exact one is also what stops a
# node with no such device from passing this for saying "No such device".
device_error="$(guest sh -c 'mknod /dev/sp-node b 7 0 && dd if=/dev/sp-node of=/dev/null bs=512 count=1' 2>&1 || true)"
if grep --quiet 'Operation not permitted' <<< "$device_error"; then
  pass "the machine cannot open one of the node's block devices, even through a node it made itself"
elif grep --quiet 'records out' <<< "$device_error"; then
  fail "the machine read one of the node's block devices, which this mode is meant to have given up"
else
  fail "the machine was refused the node's block device for another reason: ${device_error:-nothing}"
fi

step "asserting the files the chart maintains inside the machine"
check "the machine has the pod's host name" \
  guest sh -c '[ "$(cat /etc/hostname)" = "oci-web-0" ]'
check "the machine can resolve names" guest sh -c 'grep -q nameserver /etc/resolv.conf'
check "the machine's host table is the pod's" guest sh -c 'grep -q oci-web-0 /etc/hosts'

step "asserting a claimed file is left alone"
guest sh -c 'touch /etc/.stateful-pods-ignore.resolv.conf; echo "nameserver 1.1.1.1" > /etc/resolv.conf'
kc delete pod oci-web-0 --wait >/dev/null
wait_ready oci-web-0
check "the claimed resolver survived the restart" \
  guest sh -c 'grep -q "1.1.1.1" /etc/resolv.conf'
check "the unclaimed host name was still refreshed" \
  guest sh -c '[ "$(cat /etc/hostname)" = "oci-web-0" ]'
guest sh -c 'rm -f /etc/.stateful-pods-ignore.resolv.conf'

step "asserting the machine's output reaches the pod's logs"
# Logs can lag a restart by a moment, so this waits rather than racing.
# The output is captured before it is searched. Piping it into `grep -q` would
# make grep exit at the first match, and the SIGPIPE that gives kubectl fails the
# whole pipeline under `pipefail` - a match reported as a failure, and only for
# output large enough that the producer has not finished writing.
boot_logged=0
for _ in $(seq 1 20); do
  machine_output="$(kc logs oci-web-0 --container guest --tail 400 2>/dev/null || true)"
  if grep -qiE 'Detected virtualization|Reached target|systemd .* running in system mode' \
      <<< "$machine_output"; then
    boot_logged=1
    break
  fi
  sleep 2
done
if [[ "$boot_logged" -eq 1 ]]; then
  pass "the machine's boot is visible in the pod's logs"
else
  echo "--- what the pod's logs held ---" >&2
  kc logs oci-web-0 --container guest --tail 20 >&2 2>&1 || true
  fail "nothing the machine printed reached the pod's logs"
fi

step "asserting the machine shuts down rather than being killed"
started="$(date +%s)"
kc delete pod oci-web-0 --wait >/dev/null
elapsed=$(( $(date +%s) - started ))
guest_ready() {
  kc get pod oci-web-0 \
    --output "jsonpath={.status.containerStatuses[?(@.name=='guest')].ready}" 2>/dev/null || true
}
if [[ "$elapsed" -lt 100 ]]; then
  pass "the machine stopped in ${elapsed}s, well inside the 120s grace period"
else
  fail "the machine took ${elapsed}s to stop, which means it was killed rather than asked"
fi
# The machine is booting again, which is the window in which readiness must be
# negative. Watching the transition is the only way to tell a probe that reports
# the truth from one that always says yes.
step "asserting readiness follows the machine's boot, not the pod's existence"
saw_not_ready=0
became_ready=0
for _ in $(seq 1 300); do
  case "$(guest_ready)" in
    false) saw_not_ready=1 ;;
    true)  became_ready=1; break ;;
  esac
  sleep 1
done
if [[ "$saw_not_ready" -eq 1 ]]; then
  pass "the machine reported itself not ready while its operating system was starting"
else
  fail "readiness was never negative, so the probe is not reporting the machine's state"
fi
if [[ "$became_ready" -eq 1 ]]; then
  pass "the machine reported itself ready once its operating system had started"
else
  fail "the machine never became ready"
fi

wait_ready oci-web-0

# ------------------------------------------------- volumes beside the root ---
step "asserting the volume the machine declares beside its root filesystem"
# A rendering test can see the claim template and the mount. What only a cluster
# can answer is whether the path inside the *machine* - after the root change -
# really is that volume, or a directory on the root filesystem that looks like
# one. The whole risk of mounting a volume inside another volume's mount point
# is that it silently does not happen, and a directory is what that failure
# leaves behind.
check "the declared volume has a claim of its own" kc get pvc data-oci-web-0
claim_size="$(kc get pvc data-oci-web-0 --output \
  "jsonpath={.spec.resources.requests.storage}")"
if [[ "$claim_size" == "1Gi" ]]; then
  pass "the claim was provisioned at the size the machine declared"
else
  fail "the claim asks for '${claim_size:-nothing}'"
fi

if guest sh -c 'grep -q " /var/lib/data " /proc/mounts'; then
  pass "the declared path is a mount inside the machine, not a directory on the root"
else
  fail "/var/lib/data is not a mount point inside the machine"
fi

# The mount's source, not its device number. On a cluster whose storage hands
# out directories of one node filesystem - which is what kind's provisioner
# does, and what a hostPath class does anywhere - two different volumes have the
# same st_dev, so comparing device numbers would report a machine whose volume
# never mounted as correct. The fourth field of mountinfo is the root of the
# mount within its filesystem, which is the subdirectory the claim actually is.
mountinfo="$(guest cat /proc/self/mountinfo)"
root_source="$(awk '$5 == "/" {print $4; exit}' <<< "$mountinfo")"
data_source="$(awk '$5 == "/var/lib/data" {print $4; exit}' <<< "$mountinfo")"
if [[ -n "$root_source" && -n "$data_source" && "$root_source" != "$data_source" ]]; then
  pass "the declared path is a different volume from the machine's root filesystem"
else
  fail "/var/lib/data comes from '${data_source:-nothing}' and / from '${root_source:-nothing}'"
fi

mounted_in_steps="$(kc get pod oci-web-0 --output \
  "jsonpath={.spec.initContainers[*].volumeMounts[?(@.name=='data')].name}")"
if [[ -z "$mounted_in_steps" ]]; then
  pass "no preparation step was given the declared volume"
else
  fail "a preparation step mounts the declared volume"
fi

step "asserting that a restart does not re-seed"
guest sh -c 'echo "written by the guest" > /etc/guest-state'
guest sh -c 'echo "written to the data volume" > /var/lib/data/witness'
before="$(guest cat /.stateful-pods/provisioned)"
kc delete pod oci-web-0 --wait >/dev/null
wait_ready oci-web-0

if [[ "$(guest cat /etc/guest-state)" == "written by the guest" ]]; then
  pass "the guest's own file survived the restart"
else
  fail "the volume was re-seeded and the guest's file is gone"
fi
if [[ "$(guest cat /.stateful-pods/provisioned)" == "$before" ]]; then
  pass "the seeding record is unchanged by an ordinary restart"
else
  fail "the seeding record was rewritten on an ordinary restart"
fi
if [[ "$(guest cat /var/lib/data/witness)" == "written to the data volume" ]]; then
  pass "what the machine wrote to its declared volume survived the restart"
else
  fail "the declared volume did not survive the pod being replaced"
fi

# ------------------------------------------------------- guest provisioning ---
# The capability's headline, and the failure it exists to prevent, one after the
# other. Both are here rather than in the unit suites because neither can be
# proved by rendering: whether cloud-init inside a real machine read the seed the
# chart wrote, and whether a machine on an image that cannot run it stops instead
# of booting with no way in.
step "installing a machine provisioned by cloud-init from raw user-data"
helm --kube-context "$CONTEXT" upgrade --install cloudinit "$CHART" \
  --namespace "$NAMESPACE" \
  --values test/integration/cloudinit.yaml \
  --set "shim.image=$SHIM_IMAGE" \
  --set "machines.web.source.reference=$SOURCE_REFERENCE" \
  --wait --timeout 10m >/dev/null
wait_ready cloudinit-web-0

assert_default_filter cloudinit-web-0

step "asserting the machine was provisioned"
ci() { kc exec cloudinit-web-0 --container guest -- "$@"; }

# The seed, where cloud-init's NoCloud datasource looks for it. Asserted on the
# machine's own filesystem, after the root change, so this is the volume and not
# a directory in the chart's image.
check "the seed is in the machine's own root filesystem" \
  ci test -f /var/lib/cloud/seed/nocloud/user-data
check "the seed carries an instance identity" \
  ci test -f /var/lib/cloud/seed/nocloud/meta-data
check "the drop-in the chart owns is in the machine" \
  ci test -f /etc/cloud/cloud.cfg.d/99-stateful-pods.cfg
# The marker the upstream builder writes into every LXC image it publishes, which
# the fixture carries on purpose. With it in place every unit's condition fails
# and every OpenRC script warns and stops, so a chart that wrote a seed and left
# it would provision nothing while looking like it had.
check "the marker that would have made the seed a no-op is gone" \
  ci test ! -e /etc/cloud/cloud-init.disabled

# That cloud-init ran is not the same as that it succeeded. `status` reports the
# difference, and a machine whose modules all failed would still have "run".
#
# Waited for rather than read once. Readiness is the machine's init system
# reporting that it finished starting, which happens while cloud-init's later
# stages are still going - so reading the status at that moment finds "running"
# on a machine that goes on to succeed. `--wait` would block with no bound, and
# a suite that hangs is worse than one that fails.
provision_status=""
for _ in $(seq 1 90); do
  provision_status="$(ci cloud-init status --long 2>&1 | tr -d '\r' || true)"
  case "$provision_status" in
    *"status: done"*|*"status: error"*|*"status: degraded"*) break ;;
  esac
  sleep 5
done
if grep --quiet '^status: done' <<< "$provision_status"; then
  pass "cloud-init reports the run as done rather than merely started"
else
  echo "--- what cloud-init reported ---" >&2
  echo "$provision_status" >&2
  fail "cloud-init did not finish successfully inside the machine"
fi
if grep --quiet 'DataSourceNoCloud' <<< "$provision_status"; then
  pass "cloud-init read the seed the chart wrote, and not some other datasource"
else
  fail "cloud-init did not use the NoCloud seed: $provision_status"
fi

step "asserting the user-data produced a user somebody can log in as"
check "the user the user-data asked for exists" ci id maxim
check "the key the user-data supplied is the user's" \
  ci sh -c 'grep -q "stateful-pods-integration-fixture" /home/maxim/.ssh/authorized_keys'
check "the commands the user-data asked for ran" ci test -f /etc/provisioned-by-cloud-init

# The assertion that is a login rather than a claim that one would work. From
# inside the machine to itself, over its own SSH server, with the private half of
# the pair whose public half went in through user-data - so what is proved is
# that the key authenticates and not merely that a file with the right bytes in
# it is on disk.
step "logging into the machine over SSH with the key the user-data supplied"
# Retried, for the same reason the status above is waited for: cloud-init
# regenerates this machine's SSH host keys as part of provisioning it, and the
# server is restarted around that. A single attempt would be a race between the
# assertion and the thing it is asserting.
login=""
for _ in $(seq 1 30); do
  login="$(ci sh -c 'ssh -i /root/fixture-key \
      -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o BatchMode=yes -o ConnectTimeout=10 \
      maxim@127.0.0.1 "id -un"' 2>&1 | tr -d '\r' || true)"
  grep --quiet --line-regexp maxim <<< "$login" && break
  sleep 5
done
if grep --quiet --line-regexp maxim <<< "$login"; then
  pass "an SSH login as the provisioned user, authenticated by the provisioned key, succeeds"
else
  fail "the SSH login did not land as maxim: ${login:-nothing}"
fi

# The chart still owns the three files it writes on every boot, and the CNI still
# owns the address. cloud-init writing either would be the dangerous half of the
# division of labour, and the drop-in is what keeps it away from them.
step "asserting provisioning did not take the machine's own configuration away"
check "the machine still has the pod's host name" \
  ci sh -c '[ "$(cat /etc/hostname)" = "cloudinit-web-0" ]'
check "the machine can still resolve names" ci sh -c 'grep -q nameserver /etc/resolv.conf'
# The address the cluster assigned, as the machine itself sees it. Read from
# /proc rather than with `ip`, which is a package a minimal image need not have -
# and compared against what Kubernetes says the pod's address is rather than
# against a prefix, so this cannot pass by matching some other 10.x route.
#
# This is the assertion behind the drop-in's `network: {config: disabled}`. The
# CNI configured eth0 before any container started, and a configuration written
# by cloud-init and applied on top of that takes the address away.
pod_address="$(kc get pod cloudinit-web-0 --output jsonpath='{.status.podIP}')"
[[ -n "$pod_address" ]] || fail "could not read the pod's address to compare against"
check "the machine still has the address the cluster gave it ($pod_address)" \
  ci sh -c "grep -qF '$pod_address' /proc/net/fib_trie"

# ------------------------------------------- the failure the design forbids ---
# The most important assertion in this file. On an image without cloud-init the
# seed is written, nothing reads it, and the machine boots with no users, no keys
# and no way in - which looks exactly like a successful install. The message is
# matched rather than the pod merely being observed unhealthy, because the
# message is the whole of what makes this failure survivable.
step "installing a machine whose image cannot run the backend it defaults to"
helm --kube-context "$CONTEXT" upgrade --install nocloudinit "$CHART" \
  --namespace "$NAMESPACE" \
  --values test/integration/no-cloud-init.yaml \
  --set "shim.image=$SHIM_IMAGE" \
  --set "machines.broken.source.reference=$ALPINE_SOURCE_REFERENCE" \
  --timeout 5m >/dev/null 2>&1 || true

provision_message=""
for _ in $(seq 1 90); do
  provision_message="$(kc logs nocloudinit-broken-0 --container provision 2>/dev/null || true)"
  [[ -n "$provision_message" ]] && break
  sleep 2
done

step "asserting it failed, and said what to do about it"
if [[ -z "$provision_message" ]]; then
  kc get pod nocloudinit-broken-0 --output wide >&2 2>&1 || true
  fail "the provisioning step never produced any output at all"
fi
# Every part of the message the design demands, checked separately so that a
# failure says which part went missing.
for expected in \
    "does not carry cloud-init" \
    "guest.provisioning: exec" \
    "Nothing has been written into the machine" \
    "delete this pod"; do
  if grep --quiet --fixed-strings "$expected" <<< "$provision_message"; then
    pass "the message says: $expected"
  else
    echo "--- what the step said ---" >&2
    echo "$provision_message" >&2
    fail "the message does not say: $expected"
  fi
done
check "the machine did not start" \
  bash -c "! kubectl --context '$CONTEXT' --namespace '$NAMESPACE' get pod nocloudinit-broken-0 \
    --output jsonpath='{.status.containerStatuses[?(@.name==\"guest\")].ready}' | grep -q true"
step "asserting the fix the message offers is the fix that works"
helm --kube-context "$CONTEXT" upgrade nocloudinit "$CHART" \
  --namespace "$NAMESPACE" \
  --values test/integration/no-cloud-init.yaml \
  --set "shim.image=$SHIM_IMAGE" \
  --set "machines.broken.source.reference=$ALPINE_SOURCE_REFERENCE" \
  --set "machines.broken.guest.provisioning=exec" \
  --timeout 5m >/dev/null 2>&1 || true
# Deleted rather than waited for, which is exactly what the message tells the
# user to do: a StatefulSet does not replace a pod that never became ready, so
# the new value sits in the object while the old pod goes on failing. This step
# is what proves that instruction is right.
kc delete pod nocloudinit-broken-0 --wait=false >/dev/null 2>&1 || true
wait_ready nocloudinit-broken-0
pass "the machine boots once it names the backend the message named"
# The same volume the failed run had. A seed left behind by a check that refused
# is the state that looks like success, so its absence is asserted here rather
# than in the run that could not be exec'd into at all.
check "the machine carries no cloud state, because nothing provisioned it" \
  bash -c "! kubectl --context '$CONTEXT' --namespace '$NAMESPACE' exec nocloudinit-broken-0 \
    --container guest -- test -d /var/lib/cloud"

# -------------------------------------------------- a machine's own script ---
# The backend that exists for every image that cannot run cloud-init, which is
# half the presets this project publishes. None of what it does can be proved by
# rendering: whether a Job beside a machine can reach into it at all, whether
# what it runs is the machine rather than the shim, whether a secret stays off
# the command line, and whether an unchanged script is left alone on an upgrade.
step "installing a machine configured by its own script"
kc create secret generic exec-environment \
  --from-literal=environment='SP_WITNESS=written-by-the-machines-own-script' >/dev/null
helm --kube-context "$CONTEXT" upgrade --install scripted "$CHART" \
  --namespace "$NAMESPACE" \
  --values test/integration/exec.yaml \
  --set "shim.image=$SHIM_IMAGE" \
  --set "machines.os.source.reference=$SOURCE_REFERENCE" \
  --wait --wait-for-jobs --timeout 10m >/dev/null
wait_ready scripted-os-0
# `helm --wait` waits for Jobs, so reaching here means the Job completed - which
# is the assertion, because a script that failed would have failed the release.
pass "the release did not report success until the machine's script had run"
# `--wait` alone does not wait for a Job; `--wait-for-jobs` is what does, and
# without it a release reports success while its machine is still unconfigured.

scripted() { kc exec scripted-os-0 --container guest -- "$@"; }

step "asserting the script ran inside the machine"
if [[ "$(scripted cat /etc/sp-exec-witness)" == "written-by-the-machines-own-script" ]]; then
  pass "the script ran, and its environment reached it from the Secret it named"
else
  fail "the witness file says '$(scripted cat /etc/sp-exec-witness 2>&1 || true)'"
fi
check "the script ran as the machine's own root" \
  bash -c "[ \"\$(kubectl --context '$CONTEXT' --namespace '$NAMESPACE' exec scripted-os-0 \
    --container guest -- cat /etc/sp-exec-uid)\" = 0 ]"
check "the script saw the machine's own root filesystem, not the shim's" \
  scripted test -f /etc/sp-exec-saw-the-machine
if [[ "$(scripted cat /etc/sp-exec-run-fstype)" == "tmpfs" ]]; then
  pass "the script and its environment were placed on a tmpfs, not on the volume"
else
  fail "/run inside the machine is '$(scripted cat /etc/sp-exec-run-fstype 2>&1 || true)'"
fi
check "what was placed was removed when the script finished" \
  bash -c "! kubectl --context '$CONTEXT' --namespace '$NAMESPACE' exec scripted-os-0 \
    --container guest -- test -e /run/stateful-pods/provision"

step "asserting the secret never left the Secret"
exec_job="$(kc get job --selector stateful-pods.io/machine=os \
  --output "jsonpath={.items[0].metadata.name}")"
[[ -n "$exec_job" ]] || fail "no Job was rendered for the machine's script"
job_log="$(kc logs "job/$exec_job" 2>&1 || true)"
if grep --quiet 'written-by-the-machines-own-script' <<< "$job_log"; then
  fail "the environment's content is in the Job's own logs"
else
  pass "the environment is nowhere in the Job's logs, because it was never an argument"
fi

step "asserting the identity the Job acts under reaches one pod and no more"
rules="$(kc get role scripted-os-exec --output \
  "jsonpath={range .rules[*]}{.resources[0]}/{.verbs[0]}/{.resourceNames[0]} {end}")"
if [[ "$rules" == "pods/get/scripted-os-0 pods/exec/create/scripted-os-0 " ]]; then
  pass "the Role is exactly: get one pod, exec into that same pod"
else
  fail "the Role grants '${rules:-nothing}'"
fi
check "the machine's own pod is given no cluster credentials" \
  bash -c "[ \"\$(kubectl --context '$CONTEXT' --namespace '$NAMESPACE' get pod scripted-os-0 \
    --output 'jsonpath={.spec.automountServiceAccountToken}')\" = false ]"

step "asserting an unchanged script is not run again"
pod_uid_before="$(kc get pod scripted-os-0 --output "jsonpath={.metadata.uid}")"
job_start_before="$(kc get job "$exec_job" --output "jsonpath={.status.startTime}")"
scripted sh -c 'echo "written after the first run" > /etc/sp-exec-between' >/dev/null
helm --kube-context "$CONTEXT" upgrade scripted "$CHART" \
  --namespace "$NAMESPACE" \
  --values test/integration/exec.yaml \
  --set "shim.image=$SHIM_IMAGE" \
  --set "machines.os.source.reference=$SOURCE_REFERENCE" \
  --wait --wait-for-jobs --timeout 5m >/dev/null
job_start_after="$(kc get job "$exec_job" --output "jsonpath={.status.startTime}")"
if [[ "$job_start_before" == "$job_start_after" ]]; then
  pass "an upgrade that changed nothing left the Job exactly where it was"
else
  fail "the Job was replaced by an upgrade that changed nothing"
fi
check "the machine was not replaced either" \
  bash -c "[ \"\$(kubectl --context '$CONTEXT' --namespace '$NAMESPACE' get pod scripted-os-0 \
    --output 'jsonpath={.metadata.uid}')\" = '$pod_uid_before' ]"

step "asserting a changed script runs, and does not restart the machine"
helm --kube-context "$CONTEXT" upgrade scripted "$CHART" \
  --namespace "$NAMESPACE" \
  --values test/integration/exec.yaml \
  --set "shim.image=$SHIM_IMAGE" \
  --set "machines.os.source.reference=$SOURCE_REFERENCE" \
  --set-string 'machines.os.exec.script.value=printf second > /etc/sp-exec-second' \
  --wait --wait-for-jobs --timeout 5m >/dev/null
check "the changed script ran" scripted test -f /etc/sp-exec-second
jobs_now="$(kc get job --selector stateful-pods.io/machine=os \
  --output "jsonpath={range .items[*]}{.metadata.name} {end}")"
changed_job="${jobs_now%% *}"
if [[ "$(wc -w <<< "$jobs_now")" -ne 1 ]]; then
  fail "the machine has ${jobs_now:-no} Jobs after a changed script; the old one should have gone"
fi
if [[ "$changed_job" != "$exec_job" ]]; then
  pass "the Job's name moved with the script, so the old one was removed and a new one ran"
else
  fail "the Job kept the name $exec_job across a changed script"
fi
check "the machine was not restarted by the change" \
  bash -c "[ \"\$(kubectl --context '$CONTEXT' --namespace '$NAMESPACE' get pod scripted-os-0 \
    --output 'jsonpath={.metadata.uid}')\" = '$pod_uid_before' ]"
check "what the machine wrote between the two runs is still there" \
  scripted test -f /etc/sp-exec-between

step "asserting a script that fails is a failure"
if helm --kube-context "$CONTEXT" upgrade scripted "$CHART" \
  --namespace "$NAMESPACE" \
  --values test/integration/exec.yaml \
  --set "shim.image=$SHIM_IMAGE" \
  --set "machines.os.source.reference=$SOURCE_REFERENCE" \
  --set-string 'machines.os.exec.script.value=exit 3' \
  --wait --wait-for-jobs --timeout 2m >/dev/null 2>&1
then
  fail "a script that exits non-zero was reported as a successful release"
else
  pass "a script that exits non-zero fails the release rather than passing quietly"
fi
failed_job="$(kc get job --selector stateful-pods.io/machine=os \
  --output "jsonpath={.items[0].metadata.name}")"
if kc logs "job/$failed_job" 2>&1 | grep --quiet 'exited 3'; then
  pass "the failure names the status the machine's script exited with"
else
  fail "the Job's logs do not say what the script did"
fi
check "the machine itself is still running, untouched by the failure" \
  kc get pod scripted-os-0

# ------------------------------------------------ what a machine may reach ---
# The one capability in this chart whose whole behaviour is a property of a live
# network namespace. A rendering test can read the proxy's configuration; only a
# cluster can say whether a machine under it reaches what a rule allows, is
# refused what none allows, and can still resolve a name at all - which is the
# failure that would make every name-based rule silently useless.
step "installing a machine that may reach two things and nothing else"
apiserver_ip="$(kubectl --context "$CONTEXT" --namespace default get service kubernetes \
  --output "jsonpath={.spec.clusterIP}")"
[[ -n "$apiserver_ip" ]] || fail "could not find the API server's own Service address"
helm --kube-context "$CONTEXT" upgrade --install guarded "$CHART" \
  --namespace "$NAMESPACE" \
  --values test/integration/egress.yaml \
  --set "shim.image=$SHIM_IMAGE" \
  --set "machines.os.source.reference=$SOURCE_REFERENCE" \
  --set "machines.os.network.egress.rules[0].http.authority=registry.$NAMESPACE.svc.cluster.local" \
  --set "machines.os.network.egress.rules[1].cidrs[0]=$apiserver_ip/32" \
  --set "envoy.image=$ENVOY_IMAGE" \
  --wait --timeout 10m >/dev/null
wait_ready guarded-os-0
# The machine became ready under the policy, which is not nothing: the redirect
# is installed before its init runs, so a policy that broke the boot would show
# up here and nowhere else.
pass "a machine under an egress policy boots and becomes ready"

guarded() { kc exec guarded-os-0 --container guest -- "$@"; }

step "asserting the machine can still resolve a name"
# Allowed without a rule, and the reason the whole capability works: a rule
# written as a name needs a resolver, so a policy that dropped DNS would be one
# whose every name-based rule silently failed.
if guarded getent hosts "registry.$NAMESPACE.svc.cluster.local" >/dev/null 2>&1; then
  pass "the pod's own resolver is reachable, without a rule naming it"
else
  fail "the machine cannot resolve a name, so no rule written as one could match"
fi

step "asserting layer 7 on a plaintext request"
http_status() {
  guarded python3 -c "
import sys, urllib.error, urllib.request
try:
    sys.stdout.write(str(urllib.request.urlopen(sys.argv[1], timeout=10).status))
except urllib.error.HTTPError as error:
    sys.stdout.write(str(error.code))
except Exception as error:
    sys.stdout.write('no answer: %s' % error)
" "$1" 2>/dev/null
}
allowed_path="$(http_status "http://registry.$NAMESPACE.svc.cluster.local:5000/v2/")"
if [[ "$allowed_path" == "200" ]]; then
  pass "the path the rule allows is reached"
else
  fail "the allowed path answered '${allowed_path:-nothing}'"
fi
refused_path="$(http_status "http://registry.$NAMESPACE.svc.cluster.local:5000/refused/")"
if [[ "$refused_path" == "403" ]]; then
  pass "a path the rule does not allow is refused by the proxy, with a status and not a hang"
else
  fail "the refused path answered '${refused_path:-nothing}'"
fi

step "asserting layer 4 on an address"
# A whole TLS handshake, not a connect. With a redirect in place, connect(2)
# always succeeds - it reaches the proxy, which is local - and a refusal is the
# proxy closing the connection immediately afterwards. A test that only
# connected would report every refusal as a success.
reaches() {
  guarded python3 -c "
import socket, ssl, sys
context = ssl._create_unverified_context()
try:
    with context.wrap_socket(socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=10),
                             server_hostname='kubernetes.default') as connection:
        sys.stdout.write(connection.version() or 'none')
except Exception:
    sys.stdout.write('refused')
" "$1" "$2" 2>/dev/null
}
allowed_address="$(reaches "$apiserver_ip" 443)"
if [[ "$allowed_address" == TLS* ]]; then
  pass "the address the rule allows is reached, and the handshake completes through the proxy"
else
  fail "the machine answered '${allowed_address:-nothing}' for $apiserver_ip:443, which a rule allows"
fi
refused_address="$(reaches "$apiserver_ip" 8443)"
if [[ "$refused_address" == "refused" ]]; then
  pass "a port no rule allows is refused"
else
  fail "the machine answered '${refused_address:-nothing}' for $apiserver_ip:8443, which no rule allows"
fi

step "asserting the proxy says what it did"
# Read with a wait. Envoy flushes its access log on an interval - the chart sets
# it to a second, against a default of ten - so a read taken the instant the
# connection closed can be taken before the line exists.
proxy_log=""
for _ in $(seq 1 20); do
  proxy_log="$(kc logs guarded-os-0 --container envoy 2>&1 || true)"
  if grep --quiet 'egress REFUSED' <<< "$proxy_log" \
    && grep --quiet 'egress allowed by rule apiserver' <<< "$proxy_log" \
    && grep --quiet 'egress http 403' <<< "$proxy_log"; then
    break
  fi
  sleep 1
done
if grep --quiet 'egress REFUSED' <<< "$proxy_log"; then
  pass "the proxy's own output names the connections it refused"
else
  fail "nothing in the proxy's output explains a refusal"
fi
if grep --quiet 'egress allowed by rule apiserver' <<< "$proxy_log"; then
  pass "the proxy's output names the rule that allowed a connection"
else
  fail "the proxy's output does not say which rule allowed anything"
fi
if grep --quiet 'egress http 403' <<< "$proxy_log"; then
  pass "the refused request is in the log with the status it was given"
else
  fail "the refused request is not in the proxy's output"
fi

step "asserting the privilege stayed with the step that used it"
guest_caps="$(kc get pod guarded-os-0 --output \
  "jsonpath={.spec.containers[?(@.name=='guest')].securityContext.capabilities.add}")"
if grep --quiet 'NET_ADMIN' <<< "$guest_caps"; then
  fail "the machine itself holds NET_ADMIN and could undo its own policy"
else
  pass "the machine holds no NET_ADMIN, so it cannot undo its own policy"
fi
egress_state="$(kc get pod guarded-os-0 --output \
  "jsonpath={.status.initContainerStatuses[?(@.name=='egress')].state}")"
if grep --quiet 'terminated' <<< "$egress_state"; then
  pass "the step that programmed the namespace has exited"
else
  fail "the step that programmed the namespace is '${egress_state:-missing}'"
fi
proxy_ready="$(kc get pod guarded-os-0 --output \
  "jsonpath={.status.initContainerStatuses[?(@.name=='envoy')].ready}")"
if [[ "$proxy_ready" == "true" ]]; then
  pass "the proxy is still running beside the machine, as a sidecar"
else
  fail "the proxy reports '${proxy_ready:-nothing}'"
fi

# --------------------------------------- more than one machine in a release ---
# The chart was written per machine from the first release, so this is less about
# whether it renders and more about whether the two machines are really separate
# once they are running: their own volumes, their own lifetimes, and a change to
# one that leaves the other alone.
step "installing a release that holds two machines"
helm --kube-context "$CONTEXT" upgrade --install pair "$CHART" \
  --namespace "$NAMESPACE" \
  --values test/integration/pair.yaml \
  --set "shim.image=$SHIM_IMAGE" \
  --set "machines.alpha.source.reference=$SOURCE_REFERENCE" \
  --set "machines.beta.source.reference=$SOURCE_REFERENCE" \
  --wait --timeout 10m >/dev/null
wait_ready pair-alpha-0
wait_ready pair-beta-0
pass "both machines in the release booted and became ready"

alpha() { kc exec pair-alpha-0 --container guest -- "$@"; }
beta() { kc exec pair-beta-0 --container guest -- "$@"; }

step "asserting the two machines share nothing but the release"
check "each machine has a claim of its own for its own volume" \
  bash -c "kubectl --context '$CONTEXT' --namespace '$NAMESPACE' get pvc data-pair-alpha-0 data-pair-beta-0"
alpha sh -c 'echo alpha > /var/lib/data/whose' >/dev/null
beta sh -c 'echo beta > /var/lib/data/whose' >/dev/null
if [[ "$(alpha cat /var/lib/data/whose)" == "alpha" \
   && "$(beta cat /var/lib/data/whose)" == "beta" ]]; then
  pass "a volume named the same in both machines is two volumes"
else
  fail "the machines see each other's volume: alpha has '$(alpha cat /var/lib/data/whose 2>&1 || true)', beta has '$(beta cat /var/lib/data/whose 2>&1 || true)'"
fi
alpha_host="$(alpha cat /etc/hostname)"
beta_host="$(beta cat /etc/hostname)"
if [[ "$alpha_host" != "$beta_host" ]]; then
  pass "each machine has its own identity inside itself ($alpha_host, $beta_host)"
else
  fail "both machines answer to $alpha_host"
fi

step "asserting one machine's life is its own"
beta_uid_before="$(kc get pod pair-beta-0 --output "jsonpath={.metadata.uid}")"
kc delete pod pair-alpha-0 --wait=true >/dev/null
wait_ready pair-alpha-0
check "the machine that was deleted came back with its volume" \
  bash -c "[ \"\$(kubectl --context '$CONTEXT' --namespace '$NAMESPACE' exec pair-alpha-0 \
    --container guest -- cat /var/lib/data/whose)\" = alpha ]"
check "the other machine was not touched" \
  bash -c "[ \"\$(kubectl --context '$CONTEXT' --namespace '$NAMESPACE' get pod pair-beta-0 \
    --output 'jsonpath={.metadata.uid}')\" = '$beta_uid_before' ]"

step "asserting a change to one machine leaves the other alone"
alpha_uid_before="$(kc get pod pair-alpha-0 --output "jsonpath={.metadata.uid}")"
beta_uid_before="$(kc get pod pair-beta-0 --output "jsonpath={.metadata.uid}")"
helm --kube-context "$CONTEXT" upgrade pair "$CHART" \
  --namespace "$NAMESPACE" \
  --values test/integration/pair.yaml \
  --set "shim.image=$SHIM_IMAGE" \
  --set "machines.alpha.source.reference=$SOURCE_REFERENCE" \
  --set "machines.beta.source.reference=$SOURCE_REFERENCE" \
  --set-string "machines.alpha.hostname=alpha-renamed" \
  --wait --timeout 5m >/dev/null
wait_ready pair-alpha-0
if [[ "$(kc get pod pair-alpha-0 --output "jsonpath={.metadata.uid}")" != "$alpha_uid_before" ]]; then
  pass "the machine whose values changed was replaced"
else
  fail "the machine whose values changed was not replaced"
fi
if [[ "$(kc get pod pair-beta-0 --output "jsonpath={.metadata.uid}")" == "$beta_uid_before" ]]; then
  pass "the machine whose values did not change was left running"
else
  fail "a change to one machine replaced the other"
fi

# ------------------------------------------------------- a source with no shell ---
step "installing a machine whose source carries no shell and no GNU tar"
helm --kube-context "$CONTEXT" upgrade --install alpine "$CHART" \
  --namespace "$NAMESPACE" \
  --values test/integration/oci-alpine.yaml \
  --set "shim.image=$SHIM_IMAGE" \
  --set "machines.tiny.source.reference=$ALPINE_SOURCE_REFERENCE" \
  --wait --timeout 5m >/dev/null
wait_ready alpine-tiny-0

assert_default_filter alpine-tiny-0

step "asserting the machine the old seeding path refused"
tiny() { kc exec alpine-tiny-0 --container guest -- "$@"; }
check "the volume carries a seeding record" tiny test -f /.stateful-pods/provisioned
check "the source image's content is on the volume" tiny test -f /etc/sp-alpine-marker
# The two properties that made this image unusable as a source before: the old
# seeding step executed inside it and copied it out with its own archiver.
check "the source really provides no bash" tiny sh -c 'test ! -e /bin/bash'
check "the source's own tar really is busybox" \
  tiny sh -c 'tar --version 2>&1 | grep -q busybox'
check "the machine's own init is process 1" \
  tiny sh -c '[ "$(cat /proc/1/comm)" != "boot.sh" ] && [ "$(cat /proc/1/comm)" != "bash" ]'
check "the machine has the pod's host name" \
  tiny sh -c '[ "$(cat /etc/hostname)" = "alpine-tiny-0" ]'
# Asserted on this machine as well as on the systemd one, because systemd fills
# in parts of /dev itself and would mask a gap the chart is supposed to close.
# Busybox init fills in nothing, so what is there is what the boot script put
# there.
assert_terminal alpine-tiny-0 \
  "a shell opened with a terminal gets one in a machine whose init does nothing to /dev"

# ------------------------------------------------------------- preset source ---
# The first machines here that name a distribution rather than a reference.
#
# Two presets rather than four, and these two on purpose. Debian and Ubuntu take
# the same path through the chart and the same path through the seeding step as
# the oci machine above already does - a GNU-tar systemd root filesystem from a
# registry - and each is another 100 MB of download and another 700 MB on the
# node for no path that is not already covered.
#
# Alpine and Void are the ones that are new, though not for the same reason the
# proposal expected. Alpine provides only busybox tar, which is the case the
# seeding step refused outright until it stopped using the source's own
# archiver. Void turns out to ship GNU tar 1.35 - so its interest is its init,
# which is runit: the only machine anywhere in this suite that boots something
# other than systemd or busybox init.
#
# The catalog is rewritten to point at the in-cluster registry. What is being
# asserted is that a name resolves and that what it resolves to boots; that this
# project's published references resolve is asserted where they are published.
#
# This runs before the section that takes the registry away, and has to: that
# section deletes the registry pod, and the port forward opened once at the top
# of this file dies with it and is never reopened.
if ! command -v crane >/dev/null 2>&1; then
  skip "the preset assertions: crane is needed to build a preset and was not found"
else
  node_arch="$(kubectl --context "$CONTEXT" get nodes \
    --output "jsonpath={.items[0].status.nodeInfo.architecture}")"
  PRESET_CHART_DIR="$(mktemp -d)"
  cp -R "$CHART" "$PRESET_CHART_DIR/stateful-pods"
  preset_chart="$PRESET_CHART_DIR/stateful-pods"
  preset_catalog="$preset_chart/presets.yaml"

  step "building the presets this cluster will use, for $node_arch"
  # One architecture, because the cluster has one. The published presets cover
  # every architecture the project builds for; that is asserted when they are
  # published, and building both here would double a large download to prove
  # something no node in this cluster can execute.
  built="$(./hack/preset-build.sh \
    --repository "$REGISTRY_LOCAL/stateful-pods-" \
    --platforms "linux/$node_arch" \
    alpine-3.24 void-current)" \
    || fail "the preset build did not complete"

  while IFS=$'\t' read -r preset build reference; do
    [[ -n "$preset" ]] || continue
    pass "$preset: built from the $build upstream build"
    # The same image, named as the cluster reaches it. A registry stores by
    # repository path rather than by the host it was reached on, so the digest
    # is the digest either way - but only if the path is the same one. It is
    # taken off the reference the build reported rather than composed from the
    # preset's name: a preset publishes into a package named for its
    # distribution, so `alpine-3.24` lands in `stateful-pods-alpine` and a path
    # rebuilt from the name would name a repository that does not exist.
    in_cluster="$REGISTRY_IN_CLUSTER/${reference#*/}"
    ./hack/preset-bump.sh --catalog "$preset_catalog" "$preset" "$in_cluster" >/dev/null \
      || fail "$preset: could not point the test catalog at $in_cluster"
  done <<< "$built"

  # The release's own tag is the name a person pulls, and it is the only
  # reference the build moves rather than creates. Everything else here is
  # asserted against what the build reported; this is asserted against the
  # registry, because "the tag followed" is a claim about the registry.
  step "asserting each release tag names the build just published"
  while IFS=$'\t' read -r preset build reference; do
    [[ -n "$preset" ]] || continue
    rolling_tag="$(preset_release "$preset")"
    [[ -n "$rolling_tag" ]] || fail "$preset: no line in images/presets/presets.list"
    repository="${reference%@*}"
    rolling="$(crane digest "$repository:$rolling_tag")" \
      || fail "$preset: $repository:$rolling_tag does not resolve"
    if [[ "$rolling" == "${reference##*@}" ]]; then
      pass "$preset: $repository:$rolling_tag is the build just published"
    else
      fail "$preset: $repository:$rolling_tag is $rolling, not ${reference##*@}"
    fi
  done <<< "$built"

  # A run that dies between the index push and the rolling tag leaves the tag on
  # whatever it named before. Nothing here can produce that state honestly, so it
  # is produced by hand - and the next build has to put it back, without
  # republishing the dated tag it correctly leaves alone. That repair is the
  # whole reason the already-published path sets the tag at all, and it is a line
  # that can be deleted without any other assertion here noticing.
  step "moving a release tag off its build, the way an interrupted run would"
  alpine_release="$(preset_release alpine-3.24)"
  # Read with the shell rather than cut, for the reason hack/preset-build.sh
  # gives at length: BSD cut has no long options at all, so `cut --fields 3` is a
  # line that works on the runner and not on the machine somebody is writing the
  # change on. `|| true` because the guard below is the diagnostic - under
  # errexit a grep that matches nothing takes the script out before the message
  # written for exactly that case can be printed.
  IFS=$'\t' read -r _ _ alpine_reference \
    <<< "$(grep --max-count 1 -- '^alpine-3.24	' <<< "$built" || true)"
  [[ -n "$alpine_reference" ]] || fail "the build reported no reference for alpine-3.24"
  alpine_repository="${alpine_reference%@*}"
  stray_tag="$(crane ls "$alpine_repository" | grep --max-count 1 -- "-$node_arch\$" || true)"
  [[ -n "$stray_tag" ]] || fail "the alpine preset published no per-architecture tag to point at"
  crane tag "$alpine_repository:$stray_tag" "$alpine_release" \
    || fail "could not move $alpine_repository:$alpine_release onto $stray_tag"
  check "the release tag now names something other than the build" \
    test "$(crane digest "$alpine_repository:$alpine_release")" != "${alpine_reference##*@}"

  # A published tag is never republished, which is the promise that makes a
  # machine's origin reproducible. The build says so; this is where a registry
  # exists to check it against.
  step "asserting a published build is not republished"
  rebuilt="$(./hack/preset-build.sh \
    --repository "$REGISTRY_LOCAL/stateful-pods-" \
    --platforms "linux/$node_arch" \
    alpine-3.24 void-current 2>"$PRESET_CHART_DIR/rebuild.log")" \
    || fail "the second preset build did not complete"
  if [[ "$rebuilt" == "$built" ]]; then
    pass "a second build resolves both presets to the digests already published"
  else
    fail "a second build changed what a published tag resolves to"
  fi
  check "the second build said it was leaving the published tags alone" \
    grep --quiet "is already published, leaving it alone" "$PRESET_CHART_DIR/rebuild.log"
  check "the second build put the release tag back on its build" \
    test "$(crane digest "$alpine_repository:$alpine_release")" = "${alpine_reference##*@}"

  for preset in alpine-3.24 void-current; do
    release="preset-${preset%%-*}"
    pod="$release-os-0"

    # The backend each preset can actually serve, which is a property of the
    # upstream and not of this suite. Alpine is built from the cloud variant, so
    # it takes the default; Void's upstream publishes no cloud variant at all, so
    # a Void machine has to say `exec` or the pod fails by design. Naming it
    # here is the same thing a user has to do, and getting it wrong is what the
    # refusal asserted earlier in this file is for.
    case "$preset" in
      void-current) preset_backend="exec" ;;
      *)            preset_backend="cloud-init" ;;
    esac

    step "installing a machine that names the $preset preset, provisioned by $preset_backend"
    helm --kube-context "$CONTEXT" upgrade --install "$release" "$preset_chart" \
      --namespace "$NAMESPACE" \
      --values test/integration/preset.yaml \
      --set "shim.image=$SHIM_IMAGE" \
      --set "machines.os.source.name=$preset" \
      --set "machines.os.guest.provisioning=$preset_backend" \
      --wait --timeout 10m >/dev/null
    wait_ready "$pod"

    assert_default_filter "$pod"

    step "asserting the $preset machine"
    osguest() { kc exec "$pod" --container guest -- "$@"; }

    check "the volume carries a seeding record" osguest test -f /.stateful-pods/provisioned
    # Without this the record holds a digest and nothing else, and which preset
    # the machine was made from stops being answerable once that reference ages
    # out of the catalog.
    check "the record names the preset the machine was made from" \
      osguest sh -c "grep -q '\"preset\": \"$preset\"' /.stateful-pods/provisioned"
    check "the record still names the oci kind the scripts were given" \
      osguest sh -c "grep -q '\"kind\": \"oci\"' /.stateful-pods/provisioned"

    # The architecture assertion, and the reason it is this one: a root
    # filesystem built for another architecture seeds without a single error and
    # then cannot execute anything in itself. A machine whose own init is
    # process 1 has already executed the rootfs, so reaching here is the proof.
    # The ELF header is read as well, so that a failure says which architecture
    # arrived rather than only that nothing ran.
    check "the machine's own init is process 1, not the chart's" \
      osguest sh -c '[ "$(cat /proc/1/comm)" != "boot.sh" ] && [ "$(cat /proc/1/comm)" != "bash" ]'
    case "$node_arch" in
      amd64) want_machine="3e00" ;;
      arm64) want_machine="b700" ;;
      *) want_machine="" ;;
    esac
    if [[ -z "$want_machine" ]]; then
      skip "$preset: no ELF machine type known for $node_arch"
    else
      got_machine="$(osguest sh -c \
        'dd if=/bin/sh bs=1 skip=18 count=2 2>/dev/null | od -An -tx1 | tr -d " \n"' || true)"
      if [[ "$got_machine" == "$want_machine" ]]; then
        pass "the rootfs was built for the node's own architecture ($node_arch)"
      else
        fail "the rootfs reports ELF machine '${got_machine:-nothing}', not $want_machine for $node_arch"
      fi
    fi

    # What each of these two is here to prove, which is not the same thing.
    case "$preset" in
      alpine-3.24)
        check "the source really provides only busybox tar" \
          osguest sh -c 'tar --version 2>&1 | grep -q busybox'
        # This preset is built from the upstream's cloud variant, and carrying
        # cloud-init is the entire reason for that choice rather than a detail of
        # it. Asserted inside a booted machine because that is where it has to be
        # true - the layer containing a file proves nothing about what the
        # seeding step put on the volume.
        check "the preset carries cloud-init" \
          osguest sh -c 'test -x /usr/bin/cloud-init && test -d /etc/cloud'
        # The upstream publishes it installed and disabled, by a marker every
        # unit and every OpenRC script tests. A backend that checked the line
        # above and stopped there would find cloud-init, write a seed, and
        # produce a machine with no users and no keys - the failure the loud
        # check exists to prevent, reached from a direction the check does not
        # cover. So the marker's removal is asserted rather than its presence:
        # this machine was provisioned, and it could only have been if the
        # marker went.
        check "the marker that would have made the seed a no-op is gone" \
          osguest sh -c '! test -e /etc/cloud/cloud-init.disabled'
        # This is the only place the OpenRC half of the check runs against a real
        # machine. Every other cloud-init assertion in this file is systemd's,
        # and the two are genuinely different mechanisms: systemd gates on a unit
        # condition and a generator, Alpine's service scripts test the marker by
        # hand in shell. /var/lib/cloud is the right thing to look at - the image
        # does not ship it, and cloud-init creates it the moment a stage runs.
        check "cloud-init really ran, under an init system that is not systemd" \
          osguest sh -c 'test -d /var/lib/cloud'
        check "it ran from the seed the chart wrote" \
          osguest sh -c 'test -f /var/lib/cloud/seed/nocloud/meta-data'
        ;;
      void-current)
        check "the machine booted an init that is neither systemd nor busybox" \
          osguest sh -c '[ "$(cat /proc/1/comm)" = "runit" ]'
        # The upstream publishes no cloud variant of Void, so this preset is the
        # `default` one and serves the exec backend only. It is asserted rather
        # than documented because the asymmetry between the four presets is the
        # thing a reader is most likely to assume away.
        check "the Void preset carries no cloud-init" \
          osguest sh -c '! command -v cloud-init >/dev/null 2>&1'
        ;;
    esac
    check "the machine has the pod's host name" \
      osguest sh -c "[ \"\$(cat /etc/hostname)\" = \"$pod\" ]"
  done
fi

# ------------------------------------------------- the source after seeding ---
# A machine's source is a seed, not a runtime dependency. Taking the registry
# away is the only way to prove that: a machine that still reached for its
# source on every start would depend for its whole life on a reference someone
# else controls, and would pay for a full transfer of its operating system every
# time it was rescheduled.
step "taking the registry away and restarting both seeded machines"
kc scale deployment/registry --replicas=0 >/dev/null
kc wait --for=delete pod --selector app=registry --timeout=120s >/dev/null
kc delete pod oci-web-0 alpine-tiny-0 --wait >/dev/null
if wait_ready oci-web-0 \
   && wait_ready alpine-tiny-0; then
  pass "both machines came back up with no registry to reach"
else
  fail "a seeded machine could not start once its source was unreachable"
fi
check "the guest's own file survived the registry going away" \
  guest sh -c '[ "$(cat /etc/guest-state)" = "written by the guest" ]'
kc scale deployment/registry --replicas=1 >/dev/null

# ------------------------------------------------------------- the upgrade ---
# The one assertion here that is about the migration rather than about the
# chart: the per-machine ConfigMap the previous revision rendered is
# release-owned, so `helm upgrade` deletes it, and no machine's volume is
# touched by that. It retires itself once the previous revision no longer
# renders a ConfigMap.
step "upgrading a machine installed by the previous chart revision"
previous_sha="$(git rev-parse --verify --quiet "$PREVIOUS_CHART_REF^{commit}" || true)"
if [[ -z "$previous_sha" ]]; then
  skip "the upgrade assertion: $PREVIOUS_CHART_REF does not resolve"
elif ! git cat-file -e "$previous_sha:charts/stateful-pods/templates/scripts-configmap.yaml" 2>/dev/null; then
  skip "the upgrade assertion: $PREVIOUS_CHART_REF renders no ConfigMap to migrate from"
else
  PREVIOUS_CHART_WORKTREE="$(mktemp -d)"
  git worktree add --detach --force "$PREVIOUS_CHART_WORKTREE" "$previous_sha" >/dev/null 2>&1 \
    || fail "could not check out $PREVIOUS_CHART_REF ($previous_sha) to upgrade from"
  helm --kube-context "$CONTEXT" upgrade --install migrated \
    "$PREVIOUS_CHART_WORKTREE/charts/stateful-pods" \
    --namespace "$NAMESPACE" \
    --values test/integration/oci.yaml \
    --set "shim.image=$SHIM_IMAGE" \
    --wait --timeout 5m >/dev/null
  wait_ready migrated-web-0
  check "the previous revision rendered a ConfigMap of scripts" kc get configmap migrated-web
  kc exec migrated-web-0 --container guest -- \
    sh -c 'echo "written before the upgrade" > /etc/before-upgrade' >/dev/null

  helm --kube-context "$CONTEXT" upgrade migrated "$CHART" \
    --namespace "$NAMESPACE" \
    --values test/integration/oci.yaml \
    --set "shim.image=$SHIM_IMAGE" \
    --set "machines.web.source.reference=$SOURCE_REFERENCE" \
    --wait --timeout 5m >/dev/null
  wait_ready migrated-web-0
  check "the upgrade removed the ConfigMap" \
    bash -c "! kubectl --context '$CONTEXT' --namespace '$NAMESPACE' get configmap migrated-web"
  check "the machine's own file survived the upgrade" \
    kc exec migrated-web-0 --container guest -- \
      sh -c '[ "$(cat /etc/before-upgrade)" = "written before the upgrade" ]'
  check "the volume was not re-seeded by the upgrade" \
    kc exec migrated-web-0 --container guest -- test -f /.stateful-pods/provisioned
fi

# ---------------------------------------------------------------- lxc source ---
if [[ -z "$TEMPLATE_URL" ]]; then
  skip "the lxc assertions: set TEMPLATE_URL to an https template"
else
  node_arch="$(kubectl --context "$CONTEXT" get nodes \
    --output "jsonpath={.items[0].status.nodeInfo.architecture}")"
  TEMPLATE_URL="${TEMPLATE_URL//\{arch\}/$node_arch}"
  # The publishers of these templates rotate their builds: linuxcontainers.org
  # keeps a fortnight of them and deletes the rest, so a URL naming one build
  # stops resolving on a schedule that has nothing to do with this repository.
  # What that produced was a suite that went red every other week for a reason
  # no change caused, which is worse than no suite at all - a red run nobody
  # believes is a red run nobody reads.
  #
  # So the URL may say {build} where the build directory goes, and the newest
  # one the publisher is currently serving is resolved here. The checksum
  # follows it, because it is read from the SHA256SUMS beside the tarball.
  if [[ "$TEMPLATE_URL" == *"{build}"* ]]; then
    step "resolving the newest upstream build of the template"
    builds_url="${TEMPLATE_URL%%\{build\}*}"
    listing="$(curl --silent --show-error --location --fail "$builds_url" || true)"
    # The directory names are timestamps, so the newest is the last in sort
    # order. The colon in them is percent-encoded in a link and literal in the
    # text beside it, and both forms appear in one page - they are folded to one
    # before sorting so that the same build cannot be counted as two.
    build="$(grep -oE '[0-9]{8}_[0-9]{2}(%3A|:)[0-9]{2}' <<< "$listing" \
      | sed 's/%3A/:/' | sort --unique | tail -1)"
    [[ -n "$build" ]] \
      || fail "no build directory was found at $builds_url; the publisher's layout may have changed, or set TEMPLATE_URL to one build and TEMPLATE_SHA256 to its checksum"
    TEMPLATE_URL="${TEMPLATE_URL//\{build\}/${build/:/%3A}}"
    pass "the newest build the publisher serves is $build"
  fi
  if [[ -z "$TEMPLATE_SHA256" ]]; then
    step "taking the template's checksum from its publisher"
    sums_url="${TEMPLATE_URL%/*}/SHA256SUMS"
    tarball_name="${TEMPLATE_URL##*/}"
    sums="$(curl --silent --show-error --location --fail "$sums_url" || true)"
    TEMPLATE_SHA256="$(awk -v name="$tarball_name" '$2 ~ name {print $1; exit}' <<< "$sums")"
    [[ -n "$TEMPLATE_SHA256" ]] \
      || fail "could not find $tarball_name in $sums_url; set TEMPLATE_SHA256 by hand"
    pass "the template for $node_arch checksums to ${TEMPLATE_SHA256:0:12}..."
  fi
  step "installing a machine with an lxc source"
  helm --kube-context "$CONTEXT" upgrade --install lxc "$CHART" \
    --namespace "$NAMESPACE" \
    --values test/integration/lxc.yaml \
    --set "shim.image=$SHIM_IMAGE" \
    --set "machines.db.source.url=$TEMPLATE_URL" \
    --set-string "machines.db.source.sha256=$TEMPLATE_SHA256" \
    --wait --timeout 10m >/dev/null
  wait_ready lxc-db-0

  assert_default_filter lxc-db-0

  step "asserting the lxc machine's volume"
  dbguest() { kc exec lxc-db-0 --container guest -- "$@"; }
  check "the template's content is on the volume" dbguest test -e /sbin
  check "the downloaded tarball was removed" dbguest test ! -d /.stateful-pods/download
  check "the volume carries a seeding record" dbguest test -f /.stateful-pods/provisioned
  check "the machine booted from the template" dbguest sh -c 'test -e /proc/1/comm'
  check "the machine knows it is in a container" \
    dbguest sh -c 'tr "\0" "\n" < /proc/1/environ | grep -qx "container=lxc"' 
fi

echo
echo "every integration assertion held"
