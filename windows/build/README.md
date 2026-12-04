# Shared Windows boot-source build

A Kustomize Component that every `winXX/base` includes. It holds everything about building a
Windows boot source; a version only supplies parameters.

## How a version plugs in

`winXX/base/kustomization.yaml` adds two things next to this Component:

- `install-iso.yaml`: the ISO DataVolume `<BOOT_SOURCE>-install-iso`
- ConfigMap `windows-OS-install-params`, generated from `os.env`

The Component's `replacements` copy `data.OS` (`11`, `2k22`, ...) into every resource name. So
`windows-OS-install` becomes the Job, VM, ServiceAccount, RBAC and ConfigMaps
`windows-11-install*`, and each version can build in the same namespace. The Job reads the params
ConfigMap through `envFrom`.

## Parameters (`os.env`)

| Key | Example | Used for |
|---|---|---|
| `OS` | `2k25` | Resource names (`windows-2k25-install`); must match `agent/snok/Makefile` (`WIN=win2k25`) |
| `BOOT_SOURCE` | `win2k25` | Boot-source PVC/DataSource and ISO DataVolume name |
| `OS_ID` | `windows2k25` | `vm.kubevirt.io/os` on the build VM |
| `OS_NAME` | `Microsoft Windows Server 2025` | Display name |
| `WORKLOAD` | `server` | `vm.kubevirt.io/workload` |
| `EDITION` | `desktop` / `server` | Desktop-only answer-file and post-install steps |
| `DRIVER_DIR` | `2k25` | virtio-win folder (`w10`, `w11`, `2k16`, `2k19`, `2k22`, `2k25`) |
| `IMAGE_KEY`, `IMAGE_VALUE` | `/IMAGE/INDEX`, `2` | Which image in `install.wim` Setup installs |
| `PRODUCT_KEY` | (empty) | Generic install key; the block is dropped when empty |
| `TPM` | `false` | Adds a TPM to the build VM (Windows 11) |
| `DISK_SIZE` | `60Gi` | Build disk and boot-source size; must not exceed what the templates request |
| `STALL_MIN` | `150` | Fail when the build status doesn't change for this long |
| `WU_MAX_ROUNDS` | `8` | Windows Update rounds before the build gives up |
| `AGENT_TIMEOUT_MIN` | `60` (default) | VM start to first status from the guest |
| `VERIFY` | `true` (default) | Check the image on a throwaway clone before publishing it (see below) |
| `VERIFY_TIMEOUT_MIN` | `30` (default) | Time the check clone has to boot and run cloudbase-init |
| `REBUILD_SCHEDULE` | `0 1 20 * *` | Cron schedule (UTC) of the monthly rebuild; one day per version, after Patch Tuesday |
| `KEEP_BUILDS` | `2` (default) | Dated builds kept in `openshift-virtualization-os-images` |

## Image check before publishing

After sysprep shuts the build VM down, `install.sh` boots `windows-<OS>-verify`, a throwaway
clone of the new disk (`windows-verify-vm.yaml`), the way a template clone boots. Its cloud-init
volume carries user data that writes a random token to `C:\Windows\Temp\image-check.txt`; the
check passes when the guest agent returns that token. That proves specialize, OOBE, SetupComplete,
the guest agent and cloudbase-init all work. Only then is the disk cloned to the boot source.

On a failure the Job exits non-zero and prints the tail of the cloudbase-init log. The check VM
is left for debugging, and the boot source is not touched. The next build replaces the check VM.

## Install ISO and the guest filesystem alert

Once Setup has finished (the first status line from post-install), `install.sh` ejects the install
ISO with `virsh change-media --eject --live`. The build VM keeps an empty CD drive, and the
VM spec does not change. Nothing reads the ISO after Setup: post-install runs from the scripts CD,
and drivers come from the virtio-win CD.

The eject keeps a false alarm away. A mounted DVD reports a 100% full filesystem, and Windows
reports the ISO's file system type as `UDF`. KubeVirt's `GuestFilesystemAlmostOutOfSpace` rule
skips CD filesystems, but its regex is case-sensitive and lists only `udf`. Without the eject, the
alert fires (critical) for the build VM's `D:\` for the whole build, which looks like the cluster
is running out of disk. The CDFS volumes (virtio-win, scripts CD) are already skipped.

If the job logs "could not eject the install ISO", expect that alert until the build VM is
deleted. To silence it, match `alertname=GuestFilesystemAlmostOutOfSpace`,
`namespace=kubevirt-gitops`, `file_system_type=UDF`. A Windows VM's real disks are NTFS, so the
silence doesn't hide them.

KubeVirt's declarative hotplug can't do this: removing the volume from the VM spec only marks the
VM RestartRequired. A CD-ROM can only be ejected live if its volume was hotplugged, and the build
boots from this ISO.

## Builds, monthly rebuilds and rollback

Every build ends the same way:

1. The image check above passes.
2. The disk is cloned to `<BOOT_SOURCE>-<YYYY-MM>` in `openshift-virtualization-os-images`,
   labelled `kubevirt-gitops/boot-source=<BOOT_SOURCE>`. The build VM is deleted.
3. That build is cloned to `<BOOT_SOURCE>`, the PVC the DataSource points at. A previous
   `<BOOT_SOURCE>` is deleted first, so new VMs from the templates wait until the clone finishes
   (minutes with CSI clones). Running VMs have their own disks and are not affected. The
   DataSource itself is never edited: SSP owns it.
4. Dated builds past the newest `KEEP_BUILDS` are deleted.

Two things start a build:

- **Job `windows-<OS>-install`** (Argo CD PostSync hook, or `oc apply -k`): the first build. It
  exits at once if `<BOOT_SOURCE>` exists.
- **CronJob `windows-<OS>-rebuild`**: a fresh build with that month's updates, on
  `REBUILD_SCHEDULE`. It runs the Job's pod template (copied by the Component's replacements)
  and exits at once if this month's build exists. It is **suspended by default**. Turn it on
  for an environment with the commented patch in its settings Component (see
  `examples/environment/settings/kustomization.yaml`).
  To run one now:
  `oc create job --from=cronjob/windows-11-rebuild windows-11-rebuild-now -n kubevirt-gitops`
  (the Job name must contain `-rebuild-`).

Both refuse to start while the build VM `windows-<OS>-install` exists, that is while a build
runs, or after a failed one was left for debugging.

### Roll back

List the builds, then publish an older one under the boot-source name:

```
oc get pvc -n openshift-virtualization-os-images -l kubevirt-gitops/boot-source=win11
oc delete dv,pvc win11 -n openshift-virtualization-os-images --ignore-not-found
cat <<'EOF' | oc apply -f -
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataVolume
metadata:
  name: win11
  namespace: openshift-virtualization-os-images
spec:
  source:
    pvc: {namespace: openshift-virtualization-os-images, name: win11-2026-11}
  storage:
    resources:
      requests:
        storage: 64Gi
EOF
```

The next monthly rebuild publishes a new build again; suspend the CronJob to stay on the old one.

## Registry push

With the `windows/push` Component (an environment setting `IMAGE_REPOSITORY`, see
[Build once, import everywhere](../../README.md#build-once-import-everywhere)), `install.sh` also
pushes builds to `<IMAGE_REPOSITORY>/<BOOT_SOURCE>`:

- **A new build** is pushed, verified and tagged `:<YYYY-MM>` once it is published, over an existing tag of that
  month, and `:latest` moves to it.
- **No new build** (the Job finds the boot source, or the CronJob finds this month's build): the
  newest dated build is pushed if the registry doesn't have its tag. A boot source published
  before dated builds existed is pushed under the month its PVC was created. This is how the
  first sync after turning the push on fills the registry.
- **Push only:** `oc create job --from=cronjob/windows-11-rebuild windows-11-push-now -n kubevirt-gitops`
  (the Job name must contain `-push-`) pushes the newest build again, even if the tag exists.

The push runs in Pod `windows-<OS>-push` in `openshift-virtualization-os-images`, next to the
build PVCs (`push-image.yaml`):

1. `convert` (virt-launcher image, for `qemu-img`; `QEMU_IMG_IMAGE` overrides it) converts the
   disk to a compressed qcow2 at `/disk/disk.qcow2`, owned by 107 like every containerDisk, and
   packs it as one gzipped layer, on a scratch PVC of `DISK_SIZE`.
2. `push` (the Job's ose-cli image) creates the image from scratch with `oc image append`.

The Pod pushes to the tag `:candidate`. The Job then deletes the Pod and the scratch PVC and
verifies the image as the registry stores it: `verify-image.py` downloads every blob and compares
its sha256 and size with the manifest (a full download, about 2 minutes per 5 GiB). A registry
can accept an upload and still store it damaged, and importing clusters then fail to pull it.
Only after that does the Job tag `:<YYYY-MM>` and `:latest` with `oc image mirror` and log the
time, so neither tag ever points at an unverified image. A failed verification fails the Job and
leaves both tags where they were; push again with the `-push-now` Job above. A failed push fails the Job (the boot source on this cluster is already published) and
leaves the Pod and the scratch PVC for debugging; the next push replaces them.

Credentials: a robot account with write access to the repository, as Secret `windows-image-push`
in `openshift-virtualization-os-images` on the building cluster. Not in git:

```
oc create secret generic windows-image-push -n openshift-virtualization-os-images \
  --type=kubernetes.io/dockerconfigjson --from-file=.dockerconfigjson=<robot account>-auth.json
```

The Job reads it for its own `oc image` calls and mounts it into the push Pod; its Role allows
`get` on that one Secret only.

## Templates

`install.sh` renders `windows-install-vm.yaml`, `windows-verify-vm.yaml`, `clone-boot-source.yaml`,
`push-image.yaml` and `autounattend.xml`.
It replaces each at-sign placeholder with the parameter of that name and keeps or drops the lines
between `IF_<BLOCK>`/`END_<BLOCK>` markers (`TPM`, `DESKTOP`, `PRODUCT_KEY`, `SOURCE_BLOCK`,
`SOURCE_FILESYSTEM`). Rendering fails if
any placeholder is left. Don't write a marker name inside an ordinary comment: `install.sh` would
treat it as a block boundary.

`post-install.ps1` runs in the guest from the scripts CD. It reads `build-params.ps1`, which
`install.sh` writes next to it: `$DriverDir`, `$Edition`, `$WuMaxRounds`.
