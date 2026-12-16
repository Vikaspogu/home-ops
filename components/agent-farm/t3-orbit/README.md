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

The VM's original clone template references `agent-farm-ubuntu-base`. Keep that
20Gi DataVolume and its PVC after the image application retires. Before removing
`agent-farm-images`, verify the live DataVolume has `Prune=false,Delete=false`
and the golden image reconciler has stopped.

The VM requires BMI2. A KubeVirt restart from outside the guest picks a
compatible node and interrupts active sessions. Check the node with
`kubectl -n agent-farm get vmi acac5578e380aa52 -o wide` and check the guest
with `grep -w bmi2 /proc/cpuinfo`.
