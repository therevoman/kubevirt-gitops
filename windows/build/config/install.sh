#!/bin/bash
# Runs in the windows-<OS>-install Job and the monthly windows-<OS>-rebuild CronJob:
# build VM -> sysprep shutdown -> image check on a throwaway clone -> store the build as
# <BOOT_SOURCE>-<YYYY-MM> -> publish it as the boot source <BOOT_SOURCE> -> prune old builds.
# Shared by every Windows version; the parameters come from ConfigMap windows-<OS>-install-params
# (winXX/base/os.env) through envFrom.
# Idempotent: the Job (first build) exits 0 if the boot-source PVC already exists; both exit 0 if
# this month's build exists (delete it to build again).
#
# Fail fast: the Job exits non-zero as soon as the build is known to be broken, instead of waiting for
# activeDeadlineSeconds:
#  - the VM never starts reading the install ISO (CD boot prompt missed),
#  - the guest never reports status (Windows Setup stuck before post-install got the guest agent running),
#  - post-install/stage 2 reports FAILED in C:\Windows\Temp\build-status.txt,
#  - the status does not change for STALL_MIN minutes,
#  - the guest shuts down before sysprep started,
#  - the image check fails: a throwaway clone of the new disk must boot, start the guest agent and run
#    cloudbase-init user data before the boot source is published (VERIFY=false skips the check).
# On a failure the VM is left as it is for debugging; delete the Job and the VM to retry.
#
# Registry push (PUSH_REPOSITORY set, by the windows/push Component): every new build is also pushed
# as a containerDisk image <PUSH_REPOSITORY>/<BOOT_SOURCE>:<YYYY-MM>, and :latest moves to it, so
# other clusters import it (windows/import) instead of building. When there is no new build to make,
# the current build is pushed if the registry doesn't have it yet. A Job named windows-<OS>-push-...
# only pushes, even if the registry has it.
set -u

log() { echo "$(date -u +%H:%M:%S) $*"; }

# Required parameters, and the values the templates understand (hack/validate.sh runs this too)
check_params() {
  local v
  for v in OS BOOT_SOURCE OS_ID OS_NAME WORKLOAD EDITION DRIVER_DIR IMAGE_KEY IMAGE_VALUE TPM DISK_SIZE; do
    [ -n "${!v:-}" ] || { log "FAILED: parameter $v is not set (ConfigMap windows-<OS>-install-params, from winXX/base/os.env)"; exit 1; }
  done
  case "$EDITION" in desktop|server) ;; *) log "FAILED: EDITION must be desktop or server, not '$EDITION'"; exit 1 ;; esac
  case "$TPM" in true|false) ;; *) log "FAILED: TPM must be true or false, not '$TPM'"; exit 1 ;; esac
  case "$IMAGE_KEY" in /IMAGE/NAME|/IMAGE/INDEX) ;; *) log "FAILED: IMAGE_KEY must be /IMAGE/NAME or /IMAGE/INDEX"; exit 1 ;; esac
  [[ "$DISK_SIZE" =~ ^[0-9]+Gi$ ]] || { log "FAILED: DISK_SIZE must look like 60Gi, not '$DISK_SIZE'"; exit 1; }
}
check_params
PRODUCT_KEY=${PRODUCT_KEY:-}
AGENT_TIMEOUT_MIN=${AGENT_TIMEOUT_MIN:-60}   # VM start -> first status from the guest (Windows Setup + first logon)
STALL_MIN=${STALL_MIN:-150}                  # longest a single step (e.g. one Windows Update round) may take
WU_MAX_ROUNDS=${WU_MAX_ROUNDS:-8}            # Windows Update rounds before the build gives up
VERIFY=${VERIFY:-true}                       # check the new image on a throwaway clone before publishing
VERIFY_TIMEOUT_MIN=${VERIFY_TIMEOUT_MIN:-30} # clone + first boot (specialize, OOBE, cloudbase-init)
KEEP_BUILDS=${KEEP_BUILDS:-2}                # dated builds kept for rollback, including the new one
[[ "$KEEP_BUILDS" =~ ^[1-9][0-9]*$ ]] || { log "FAILED: KEEP_BUILDS must be 1 or more, not '$KEEP_BUILDS'"; exit 1; }
PUSH_REPOSITORY=${PUSH_REPOSITORY:-}         # e.g. quay.example.com/kubevirt-windows; empty: no push
# qemu-img for the push (any recent virt-launcher image has it)
QEMU_IMG_IMAGE=${QEMU_IMG_IMAGE:-registry.redhat.io/container-native-virtualization/virt-launcher-rhel9:v4.22}
case "${JOB_NAME:-${HOSTNAME:-}}" in
  *-rebuild-*) MODE=rebuild ;;               # CronJob windows-<OS>-rebuild
  *-push-*) MODE=push ;;                     # oc create job --from=cronjob/windows-<OS>-rebuild windows-<OS>-push-now
  *) MODE=initial ;;                         # Job windows-<OS>-install (Argo CD PostSync hook)
esac
[ -w "${HOME:-/}" ] || export HOME=/tmp      # oc image keeps its cache there

NAME=windows-$OS-install
ISO_DV=$BOOT_SOURCE-install-iso
IMAGES_NS=openshift-virtualization-os-images
BUILD_PVC=$BOOT_SOURCE-$(date -u +%Y-%m)   # this build, kept next to the boot source for rollback
CD_SECRET=$NAME-cd
NS=$(cat /var/run/secrets/kubernetes.io/serviceaccount/namespace)

cd /scripts || { log "FAILED: /scripts is not mounted"; exit 1; }

# Replace @KEY@ with a value in a file (the value may hold / | & characters)
subst() {  # <file> <KEY> <value>
  local v=${3//\\/\\\\}; v=${v//|/\\|}; v=${v//&/\\&}
  sed -i "s|@$2@|$v|g" "$1"
}
# Keep or drop the lines between "@IF_<BLOCK>@" and "@END_<BLOCK>@" markers
block() {  # <file> <BLOCK> <keep: true|false>
  if [ "$3" = true ]; then sed -i "/@IF_$2@/d; /@END_$2@/d" "$1"
  else sed -i "/@IF_$2@/,/@END_$2@/d" "$1"; fi
}
render() {  # <template> <output>: fill every build parameter, fail on any placeholder left over
  cp "$1" "$2"
  block "$2" TPM "$TPM"
  block "$2" DESKTOP "$([ "$EDITION" = desktop ] && echo true || echo false)"
  block "$2" PRODUCT_KEY "$([ -n "$PRODUCT_KEY" ] && echo true || echo false)"
  block "$2" SOURCE_BLOCK "${SOURCE_BLOCK:-false}"
  block "$2" SOURCE_FILESYSTEM "$([ "${SOURCE_BLOCK:-false}" = true ] && echo false || echo true)"
  for v in NAME BOOT_SOURCE ISO_DV OS_ID OS_NAME WORKLOAD EDITION DRIVER_DIR IMAGE_KEY IMAGE_VALUE PRODUCT_KEY DISK_SIZE \
           WU_MAX_ROUNDS CD_SECRET VIRTIO_WIN_IMAGE TARGET_DV SOURCE_NS SOURCE_PVC \
           VERIFY_NAME VERIFY_SECRET VERIFY_SOURCE_NS VERIFY_SOURCE_PVC \
           PUSH_NAME PUSH_REF PUSH_SECRET QEMU_IMG_IMAGE CLI_IMAGE; do
    subst "$2" $v "${!v:-}"
  done
  if grep -n '@[A-Z_]*@' "$2"; then log "FAILED: unfilled placeholders in $2"; exit 1; fi
}

# --- Registry push (see the header) ---
PUSH_SECRET=windows-image-push      # dockerconfigjson with push access, in the os-images namespace
PUSH_NAME=windows-$OS-push
# The push Pod's oc: the Job's own image (windows-install-job.yaml); bump them together.
CLI_IMAGE=registry.redhat.io/openshift4/ose-cli-rhel9:v4.22
registry_auth() {  # the push Secret, for this script's own oc image calls
  [ -s /tmp/push/.dockerconfigjson ] && return 0
  mkdir -p /tmp/push
  oc extract secret/$PUSH_SECRET -n $IMAGES_NS --keys=.dockerconfigjson --to=/tmp/push >/dev/null 2>&1 || {
    log "FAILED: cannot read Secret $IMAGES_NS/$PUSH_SECRET, the credentials for pushing to $PUSH_REPOSITORY (windows/build/README.md, Registry push)"
    exit 1; }
}
in_registry() { oc image info --registry-config=/tmp/push/.dockerconfigjson "$1" >/dev/null 2>&1; }
push_image() {  # <PVC in IMAGES_NS> <tag>: push it as <PUSH_REPOSITORY>/<BOOT_SOURCE>:<tag>, then tag :latest
  local repo=$PUSH_REPOSITORY/$BOOT_SOURCE phase="" t0
  registry_auth
  # The Pod pushes to :candidate. :<tag> and :latest, which other clusters and later runs read,
  # only move once the registry's stored copy is verified.
  PUSH_REF=$repo:candidate SOURCE_PVC=$1
  SOURCE_BLOCK=$([ "$(oc get pvc "$1" -n $IMAGES_NS -o jsonpath='{.spec.volumeMode}')" = Block ] && echo true || echo false)
  # A Pod left by an earlier failed push is replaced
  oc delete pod,pvc -n $IMAGES_NS -l app=$PUSH_NAME --ignore-not-found --wait=true >/dev/null
  render push-image.yaml /tmp/push-image.yaml
  oc apply -f /tmp/push-image.yaml >/dev/null || { log "FAILED: cannot create Pod $IMAGES_NS/$PUSH_NAME"; exit 1; }
  log "Pushing $IMAGES_NS/$1 to $repo:$2 (Pod $IMAGES_NS/$PUSH_NAME; 20-60 min)"
  t0=$(date +%s)
  until [ "$phase" = Succeeded ] || [ "$phase" = Failed ]; do
    sleep 30; phase=$(oc get pod $PUSH_NAME -n $IMAGES_NS -o jsonpath='{.status.phase}' 2>/dev/null)
  done
  oc logs $PUSH_NAME -n $IMAGES_NS -c convert 2>/dev/null | sed 's/^/  push: /'
  oc logs $PUSH_NAME -n $IMAGES_NS -c push 2>/dev/null | grep -v -i 'uploading\|^ *$' | tail -5 | sed 's/^/  push: /'
  if [ "$phase" != Succeeded ]; then
    log "FAILED: push of $1 to $repo:$2; Pod $IMAGES_NS/$PUSH_NAME is left for debugging."
    log "  Retry: oc create job --from=cronjob/windows-$OS-rebuild windows-$OS-push-now -n $NS"
    exit 1
  fi
  oc delete pod,pvc -n $IMAGES_NS -l app=$PUSH_NAME --wait=false >/dev/null
  # A registry can accept an upload and store it damaged: download it and compare the checksums
  log "Verifying the registry's copy of $PUSH_REF (a full download)"
  local out rc
  out=$(python3 /scripts/verify-image.py /tmp/push/.dockerconfigjson "$PUSH_REF" 2>&1); rc=$?
  printf '%s\n' "$out" | sed 's/^/  /'
  if [ $rc != 0 ]; then
    log "FAILED: $PUSH_REF is damaged in the registry; $repo:$2 and $repo:latest were not moved."
    log "  Retry: oc create job --from=cronjob/windows-$OS-rebuild windows-$OS-push-now -n $NS"
    exit 1
  fi
  oc image mirror --registry-config=/tmp/push/.dockerconfigjson "$PUSH_REF" "$repo:$2" >/dev/null 2>&1 \
    && oc image mirror --registry-config=/tmp/push/.dockerconfigjson "$PUSH_REF" "$repo:latest" >/dev/null 2>&1 \
    || { log "FAILED: pushed and verified $PUSH_REF, but could not tag it $repo:$2 and $repo:latest"; exit 1; }
  log "Pushed $repo:$2 in $((($(date +%s) - t0) / 60)) min, verified; $repo:latest now points to it"
}
push_current() {  # the newest build (or the boot source itself) unless the registry has it (MODE=push: always)
  local src tag
  src=$(oc get pvc -n $IMAGES_NS -l kubevirt-gitops/boot-source=$BOOT_SOURCE -o name | sed 's|.*/||' \
    | grep -E "^$BOOT_SOURCE-[0-9]{4}-[0-9]{2}\$" | sort -r | head -1)
  if [ -n "$src" ]; then tag=${src#"$BOOT_SOURCE"-}
  elif oc get pvc $BOOT_SOURCE -n $IMAGES_NS >/dev/null 2>&1; then
    # Published before dated builds existed: tag it with the month it was created
    src=$BOOT_SOURCE; tag=$(oc get pvc $BOOT_SOURCE -n $IMAGES_NS -o jsonpath='{.metadata.creationTimestamp}' | cut -c1-7)
  else log "No build of $BOOT_SOURCE in $IMAGES_NS; nothing to push"; return 0; fi
  registry_auth
  if [ $MODE != push ] && in_registry "$PUSH_REPOSITORY/$BOOT_SOURCE:$tag"; then
    log "Registry has $PUSH_REPOSITORY/$BOOT_SOURCE:$tag ($src)"; return 0
  fi
  push_image "$src" "$tag"
}

if [ $MODE = push ]; then
  [ -n "$PUSH_REPOSITORY" ] || { log "FAILED: PUSH_REPOSITORY is not set (windows/push Component)"; exit 1; }
  push_current; exit 0
fi
if [ $MODE = initial ] && oc get pvc $BOOT_SOURCE -n $IMAGES_NS >/dev/null 2>&1; then
  log "PVC $IMAGES_NS/$BOOT_SOURCE already exists; CronJob windows-$OS-rebuild refreshes it monthly. Nothing to build."
  [ -z "$PUSH_REPOSITORY" ] || push_current
  exit 0
fi
if oc get pvc $BUILD_PVC -n $IMAGES_NS >/dev/null 2>&1; then
  log "This month's build $IMAGES_NS/$BUILD_PVC already exists; delete it to build again. Nothing to build."
  oc get pvc $BOOT_SOURCE -n $IMAGES_NS >/dev/null 2>&1 \
    || log "PVC $IMAGES_NS/$BOOT_SOURCE is missing: publish the build by hand (windows/build/README.md, Roll back)"
  [ -z "$PUSH_REPOSITORY" ] || push_current
  exit 0
fi
if oc get vm $NAME -n $NS >/dev/null 2>&1; then
  log "FAILED: VM $NAME exists: a build is running, or an earlier one failed and was left for debugging. Delete it to build again."
  exit 1
fi
log "Building $OS_NAME ($EDITION, $MODE build) into $IMAGES_NS/$BUILD_PVC, published as $IMAGES_NS/$BOOT_SOURCE"

oc get dv $ISO_DV -n $NS >/dev/null 2>&1 \
  || { log "FAILED: DataVolume $ISO_DV is missing; sync the Argo CD Application to import the ISO again"; exit 1; }
log "Waiting for the ISO import (DataVolume $ISO_DV)"
oc wait dv/$ISO_DV -n $NS --for=condition=Ready --timeout=3600s || { log "ISO import failed"; exit 1; }

curl -sfk http://hyperconverged-cluster-cli-download.openshift-cnv.svc.cluster.local:8080/amd64/linux/virtctl.tar.gz -o /tmp/virtctl.tar.gz \
  && tar -xzf /tmp/virtctl.tar.gz -C /tmp/ || { log "virtctl download failed"; exit 1; }

# virtio-win image matching this CNV release. The fallback (when the CM is not readable) is pinned to
# the same minor release as the Job's ose-cli image; bump them together.
VIRTIO_WIN_IMAGE=$(oc get cm virtio-win -n openshift-cnv -o jsonpath='{.data.virtio-win-image}' 2>/dev/null)
VIRTIO_WIN_IMAGE=${VIRTIO_WIN_IMAGE:-registry.redhat.io/container-native-virtualization/virtio-win-rhel9:v4.22}
log "virtio-win image: $VIRTIO_WIN_IMAGE"

# The build VM's scripts CD: autounattend.xml with a random Administrator password for this build
# (never logged, deleted with the Secret when the Job ends), post-install.ps1, and its parameters.
mkdir -p /tmp/cd
render autounattend.xml /tmp/cd/autounattend.xml
cp post-install.ps1 /tmp/cd/
cat > /tmp/cd/build-params.ps1 <<EOF
\$DriverDir = '$DRIVER_DIR'
\$Edition = '$EDITION'
\$WuMaxRounds = $WU_MAX_ROUNDS
EOF
BUILD_PW="Bd-$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24)-7k"
sed -i "s|BUILD_ADMIN_PASSWORD|$BUILD_PW|g" /tmp/cd/autounattend.xml
unset BUILD_PW
oc create secret generic $CD_SECRET -n $NS --from-file=/tmp/cd --dry-run=client -o yaml | oc apply -f - >/dev/null \
  || { log "cannot create Secret $CD_SECRET"; exit 1; }
rm -rf /tmp/cd
VERIFY_NAME=windows-$OS-verify
VERIFY_SECRET=$VERIFY_NAME-userdata
# Both Secrets are only needed while this Job runs
trap 'oc delete secret $CD_SECRET $VERIFY_SECRET -n $NS --ignore-not-found >/dev/null' EXIT

render windows-install-vm.yaml /tmp/vm.yaml
oc apply -n $NS -f /tmp/vm.yaml || { log "cannot create VM $NAME"; exit 1; }

/tmp/virtctl start $NAME -n $NS
log "Started VM $NAME"
START=$(date +%s)

until [ "$(oc get vmi $NAME -n $NS -o jsonpath='{.status.phase}' 2>/dev/null)" = "Running" ]; do sleep 2; done
attach() {  # <vm>: point vexec, ga and guest_read at that VM's running virt-launcher pod
  POD=$(oc get pod -n $NS -l kubevirt.io/domain=$1 --field-selector=status.phase=Running -o name | head -1)
  DOM=${NS}_$1
}
attach $NAME
vexec() { oc exec -n $NS "$POD" -c compute -- "$@"; }
for n in 1 2 3 4 5; do vexec virsh domstate $DOM >/dev/null 2>&1 && break; sleep 1; done \
  || { log "cannot exec into $POD (SA needs 'use' on SCC kubevirt-controller); the CD boot prompt would time out"; vexec true; exit 1; }

# EFI shows "Press any key to boot from CD or DVD..." for a few seconds. Press "d" until the VM is
# reading the ISO in bulk, i.e. booting from it; stopping there keeps keys out of Windows Setup, where
# Space or Enter would press the focused button (Cancel) and a letter could trigger a hotkey.
ISO_DEV=$(vexec virsh domblklist $DOM | awk '/install-iso/ {print $1}')
# (if the ISO's device is not found, the totals for all disks work too: the blank root disk is barely read)
log "VMI running ($POD); pressing 'd' for the CD boot prompt (ISO device: ${ISO_DEV:-unknown, using all disks})"
# Multi-architecture media (e.g. the Windows 10 Media Creation Tool ISO) then stops at a Windows Boot
# Manager menu (64-bit / 32-bit) with no timeout: the ISO reads stall at a few MiB. Enter there starts
# the default, highlighted entry (64-bit).
booted=0; prev=-1; still=0; enters=0
for i in $(seq 1 120); do
  rd=$(vexec virsh domblkstat $DOM $ISO_DEV 2>/dev/null | awk '$2 == "rd_bytes" {s += $3} END {print s + 0}')
  if [ "${rd:-0}" -gt 52428800 ]; then booted=1; break; fi
  if [ "${rd:-0}" -gt 1048576 ] && [ "$rd" = "$prev" ]; then still=$((still + 1)); else still=0; fi
  prev=$rd
  if [ $still -ge 8 ] && [ $enters -lt 3 ]; then
    log "ISO reads stalled at $((rd / 1048576)) MiB: Windows Boot Manager menu (multi-architecture media?); pressing Enter"
    vexec virsh send-key $DOM KEY_ENTER >/dev/null 2>&1
    enters=$((enters + 1)); still=0
  elif [ $still -eq 0 ]; then
    vexec virsh send-key $DOM KEY_D >/dev/null 2>&1
  fi
  sleep 1
done
[ $booted = 1 ] || { log "FAILED: the VM did not boot from the install ISO within 120s (CD boot prompt missed?)"; exit 1; }
log "Booting from the install ISO ($((rd / 1048576)) MiB read)"

# Guest agent file read (empty output when the agent or the file is not there)
ga() { vexec virsh qemu-agent-command $DOM "$1" 2>/dev/null; }
guest_read() {  # <path with forward slashes> [<bytes from the end>]
  local h out
  h=$(ga "{\"execute\":\"guest-file-open\",\"arguments\":{\"path\":\"$1\",\"mode\":\"r\"}}" | sed -n 's/.*"return":\([0-9]*\).*/\1/p')
  [ -n "$h" ] || return 0
  [ -n "${2:-}" ] && ga "{\"execute\":\"guest-file-seek\",\"arguments\":{\"handle\":$h,\"offset\":-$2,\"whence\":\"end\"}}" >/dev/null
  out=$(ga "{\"execute\":\"guest-file-read\",\"arguments\":{\"handle\":$h,\"count\":${2:-4096}}}")
  ga "{\"execute\":\"guest-file-close\",\"arguments\":{\"handle\":$h}}" >/dev/null
  sed -n 's/.*"buf-b64":"\([^"]*\)".*/\1/p' <<<"$out" | base64 -d 2>/dev/null | tr -d '\r\000'
}

log "Installing Windows; following C:\\Windows\\Temp\\build-status.txt through the guest agent"
last=""; last_change=$START
while :; do
  phase=$(oc get vmi $NAME -n $NS -o jsonpath='{.status.phase}' 2>/dev/null)
  case "$phase" in
    Succeeded|"") break ;;
    Failed) log "FAILED: VMI failed"; exit 1 ;;
  esac
  now=$(date +%s)
  st=$(guest_read C:/Windows/Temp/build-status.txt | head -1)
  if [ -n "$st" ] && [ "$st" != "$last" ]; then
    # The first status comes from post-install, so Setup has finished and nothing reads the install
    # ISO any more. Eject it (the VM keeps an empty CD drive): a mounted DVD reports a 100% full
    # filesystem, and its file system type "UDF" slips past the lower-case exclusion in KubeVirt's
    # GuestFilesystemAlmostOutOfSpace alert, which then fires (critical) for the rest of the build.
    if [ -z "$last" ] && [ -n "$ISO_DEV" ]; then
      if vexec virsh change-media $DOM $ISO_DEV --eject --live >/dev/null 2>&1; then
        log "Setup finished; ejected the install ISO ($ISO_DEV)"
      else
        log "WARNING: could not eject the install ISO ($ISO_DEV); expect a GuestFilesystemAlmostOutOfSpace alert for it"
      fi
    fi
    log "guest: $st"; last=$st; last_change=$now
    if [[ "$st" == *" FAILED "* ]]; then
      log "Build failed in the guest. Last lines of C:\\Windows\\Temp\\post-install.log:"
      guest_read C:/Windows/Temp/post-install.log 3000 | tail -25
      exit 1
    fi
  fi
  if [ -z "$last" ] && [ $((now - START)) -gt $((AGENT_TIMEOUT_MIN * 60)) ]; then
    log "FAILED: no status from the guest ${AGENT_TIMEOUT_MIN} min after start; Windows Setup or the first logon is stuck (check the VM console)"
    exit 1
  fi
  if [ -n "$last" ] && [ $((now - last_change)) -gt $((STALL_MIN * 60)) ]; then
    log "FAILED: build status unchanged for ${STALL_MIN} min: $last"
    exit 1
  fi
  sleep 15
done
[[ "$last" == *"sysprep running"* ]] || { log "FAILED: the guest shut down before sysprep started (last status: ${last:-none})"; exit 1; }
log "Guest shut down after sysprep"

# Image check (E1): boot a throwaway clone of the sysprepped disk, as a template clone would, and
# pass only when cloudbase-init ran this build's user data, i.e. specialize, OOBE, SetupComplete,
# the guest agent and cloudbase-init all work. A bad image is never published.
verify_image() {  # <source namespace> <source PVC>
  VERIFY_SOURCE_NS=$1 VERIFY_SOURCE_PVC=$2
  local nonce got st t0 agent=""
  nonce=$(tr -dc 'a-z0-9' </dev/urandom | head -c 16)
  # A check VM left by an earlier failed build is replaced
  oc delete vm $VERIFY_NAME -n $NS --ignore-not-found --wait=true >/dev/null
  oc delete dv $VERIFY_NAME-rootdisk -n $NS --ignore-not-found --wait=true >/dev/null
  oc create secret generic $VERIFY_SECRET -n $NS --dry-run=client -o yaml --from-literal=userdata="#ps1_sysnative
Set-Content -Path C:\\Windows\\Temp\\image-check.txt -Value 'image-check $nonce' -Encoding ASCII" | oc apply -f - >/dev/null \
    || { log "FAILED: cannot create Secret $VERIFY_SECRET"; exit 1; }
  render windows-verify-vm.yaml /tmp/verify-vm.yaml
  oc apply -n $NS -f /tmp/verify-vm.yaml >/dev/null || { log "FAILED: cannot create VM $VERIFY_NAME"; exit 1; }
  log "Image check: booting $VERIFY_NAME, a clone of $1/$2 (up to $VERIFY_TIMEOUT_MIN min)"
  t0=$(date +%s); POD=""
  while :; do
    if [ $(($(date +%s) - t0)) -gt $((VERIFY_TIMEOUT_MIN * 60)) ]; then
      if [ -z "$agent" ]; then log "FAILED: image check: the guest agent never answered (check the $VERIFY_NAME console)"
      else
        log "FAILED: image check: cloudbase-init did not run the user data. Last lines of its log:"
        guest_read "C:/Program Files/Cloudbase Solutions/Cloudbase-Init/log/cloudbase-init.log" 3000 | tail -25
      fi
      log "VM $VERIFY_NAME is left for debugging; the boot source was not published"
      exit 1
    fi
    case "$(oc get vmi $VERIFY_NAME -n $NS -o jsonpath='{.status.phase}' 2>/dev/null)" in
      Running) ;;
      Succeeded|Failed) log "FAILED: image check: $VERIFY_NAME stopped during its first boot"; exit 1 ;;
      *) sleep 15; continue ;;   # still cloning the disk or scheduling
    esac
    [ -n "$POD" ] || attach $VERIFY_NAME
    if [ -z "$agent" ] && ga '{"execute":"guest-ping"}' | grep -q return; then
      agent=1; log "Image check: guest agent answering after $((($(date +%s) - t0) / 60)) min"
    fi
    if [ -n "$agent" ]; then
      got=$(guest_read C:/Windows/Temp/image-check.txt | head -1)
      [ "$got" = "image-check $nonce" ] && break
    fi
    sleep 15
  done
  st=$(($(date +%s) - t0))
  log "Image check passed in $((st / 60)) min: the clone booted and cloudbase-init ran its user data"
  oc delete vm $VERIFY_NAME -n $NS --wait=false >/dev/null   # its DataVolume goes with it
  oc delete secret $VERIFY_SECRET -n $NS --ignore-not-found >/dev/null
}
if [ "$VERIFY" = true ]; then verify_image $NS $NAME-rootdisk
else log "VERIFY=$VERIFY: skipping the image check"; fi

clone() {  # <target DataVolume in IMAGES_NS> <source namespace> <source PVC>
  TARGET_DV=$1 SOURCE_NS=$2 SOURCE_PVC=$3
  render clone-boot-source.yaml /tmp/clone.yaml
  oc apply -f /tmp/clone.yaml >/dev/null || { log "FAILED: cannot create DataVolume $IMAGES_NS/$1"; exit 1; }
  log "Cloning $2/$3 to $IMAGES_NS/$1"
  oc wait dv/$1 -n $IMAGES_NS --for=condition=Ready --timeout=3600s || { log "FAILED: clone to $IMAGES_NS/$1"; exit 1; }
}

# Keep the build under its dated name (the rollback source), then publish it under the boot-source
# name the DataSource points at. The DataSource itself is not changed: SSP owns it.
clone $BUILD_PVC $NS $NAME-rootdisk
oc label pvc $BUILD_PVC -n $IMAGES_NS kubevirt-gitops/boot-source=$BOOT_SOURCE --overwrite >/dev/null
oc delete vm $NAME -n $NS --wait=false >/dev/null   # its root disk goes with it

if oc get pvc $BOOT_SOURCE -n $IMAGES_NS >/dev/null 2>&1; then
  # The DataSource is not Ready until the clone below finishes, so new VMs from the templates wait
  # for a few minutes; existing VMs have their own disks and are not affected.
  log "Replacing the previous $IMAGES_NS/$BOOT_SOURCE"
  oc delete dv,pvc $BOOT_SOURCE -n $IMAGES_NS --ignore-not-found --wait=true --timeout=30m >/dev/null \
    || { log "FAILED: cannot delete the previous $BOOT_SOURCE (still in use?); $BUILD_PVC is ready to publish"; exit 1; }
fi
clone $BOOT_SOURCE $IMAGES_NS $BUILD_PVC

# Prune: keep the newest KEEP_BUILDS dated builds of this boot source
oc get pvc -n $IMAGES_NS -l kubevirt-gitops/boot-source=$BOOT_SOURCE -o name | sed 's|.*/||' \
  | grep -E "^$BOOT_SOURCE-[0-9]{4}-[0-9]{2}\$" | sort -r | tail -n +$((KEEP_BUILDS + 1)) \
  | while read -r old; do
      log "Removing old build $IMAGES_NS/$old (KEEP_BUILDS=$KEEP_BUILDS)"
      oc delete dv,pvc "$old" -n $IMAGES_NS --ignore-not-found --wait=false >/dev/null
    done

log "Done: DataSource $BOOT_SOURCE now serves $BUILD_PVC. Keep DataVolume $ISO_DV: the monthly rebuild needs it."
# Always pushed, even over an existing tag: a build made again this month replaces it
[ -z "$PUSH_REPOSITORY" ] || push_image $BUILD_PVC "${BUILD_PVC#"$BOOT_SOURCE"-}"
