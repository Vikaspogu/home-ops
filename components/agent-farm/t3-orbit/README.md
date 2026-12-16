# T3 Orbit

The `t3-orbit` Argo CD application manages the existing KubeVirt VM, SSH
LoadBalancer and internal [T3 route](https://t3-orbit.a113.casa). T3 uses
its own pairing and session authentication. SSH uses
`ssh agent@ssh-acac5578e380aa52.${CLUSTER_DOMAIN}`.

Keep the `agent-farm-foundation` application as the namespace owner. The VM
uses the existing root DataVolume `acac5578e380aa52-root`, cloud-init Secret
`acac5578e380aa52-cloudinit` and home PVC `513beaaa839505f4-home`. The guest
mounts the third disk at `/home/agent`. Git cannot recreate their contents.

The existing VM owns the root DataVolume. Both disks have a Delete reclaim
policy. Never delete the VM to move it. Keep backups of both disks and the
cloud-init Secret.

Keep the original 20Gi clone source `agent-farm-ubuntu-base` and its PVC.
Before removing `agent-farm-images`, verify the live DataVolume has
`Prune=false,Delete=false` and the golden image reconciler has stopped.
Retire the Authentik outpost before removing its Kubernetes permissions.

The portal removal also retires the `gitea-registry-cdi` Secret. The completed
import and VM use the existing PVCs. If a future import is separately approved,
restore only the `gitea-registry-cdi` ExternalSecret from
`cfd1198f:components/agent-farm/app/externalsecret.yaml` in `agent-farm` and
verify it is Ready. Leave the existing DataVolumes and claims intact.

The VM template forwards only SSH and T3. The running instance can retain
the old ports until its next restart. Network policies limit access meanwhile.

The VM requires BMI2. A KubeVirt restart from outside the guest picks a
compatible node and interrupts active sessions. Check the node with
`kubectl -n agent-farm get vmi acac5578e380aa52 -o wide` and check the guest
with `grep -w bmi2 /proc/cpuinfo`.
