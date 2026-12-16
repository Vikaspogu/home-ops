# T3 Orbit

The `t3-orbit` Argo CD application manages the existing KubeVirt VM, SSH
LoadBalancer and internal [T3 route](https://t3-orbit.a113.casa). T3 uses
its own pairing and session authentication. SSH uses
`ssh agent@ssh-acac5578e380aa52.${CLUSTER_DOMAIN}`.

Keep the `agent-farm-foundation` application as the namespace owner. The VM
uses the existing root DataVolume `acac5578e380aa52-root`, cloud-init Secret
`acac5578e380aa52-cloudinit` and home PVC `513beaaa839505f4-home`. The guest
mounts the third disk at `/home/agent`. Git cannot recreate their contents.

Back up both disks and the cloud-init Secret before adoption. The VM owns its
root DataVolume and both disks have a Delete reclaim policy. Never delete the
VM to move it. Server-side apply leaves the existing clone template alone.

During adoption the portal loses write access to VMs, disks, Services and
Secrets. Use Git for VM changes. Before retiring the portal, verify the VM
UID, both bound claims, T3 and SSH. Confirm that Argo CD tracks the two
portal-only Services under `agent-farm` so they leave with that application.

The VM requires BMI2. A KubeVirt restart from outside the guest picks a
compatible node and interrupts active sessions. Check the node with
`kubectl -n agent-farm get vmi acac5578e380aa52 -o wide` and check the guest
with `grep -w bmi2 /proc/cpuinfo`.
