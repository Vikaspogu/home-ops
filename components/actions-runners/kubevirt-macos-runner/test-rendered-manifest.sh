#!/usr/bin/env bash
set -Eeuo pipefail

readonly ROOT_DIR="$(git rev-parse --show-toplevel)"
readonly COMPONENT="${ROOT_DIR}/components/actions-runners/kubevirt-macos-runner"
readonly KUBEVIRT_CR="${ROOT_DIR}/components/kubevirt/operator/kubevirt-cr.yaml"
readonly APPLICATIONS="${ROOT_DIR}/clusters/talos/apps/30-system.yaml"
readonly MANIFEST="$(mktemp)"
trap 'rm -f -- "${MANIFEST}"' EXIT

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

kustomize build --enable-helm "${COMPONENT}" >"${MANIFEST}"

count() {
    yq ea -r "[select(.kind == \"$1\" and .metadata.name == \"$2\")] | length" "${MANIFEST}"
}

[[ "$(yq ea -r '.spec.configuration.developerConfiguration.featureGates[]' "${KUBEVIRT_CR}" | grep -cx 'Sidecar')" == "1" ]] || fail "KubeVirt CR must enable the Sidecar feature gate"

[[ "$(count ConfigMap macos-qemu-hook)" == "1" ]] || fail "macOS QEMU hook ConfigMap is missing"
[[ "$(count MutatingAdmissionPolicy kubevirt-macos-hook-sidecar)" == "1" ]] || fail "macOS hook MutatingAdmissionPolicy is missing"
[[ "$(count MutatingAdmissionPolicyBinding kubevirt-macos-hook-sidecar)" == "1" ]] || fail "macOS hook MutatingAdmissionPolicyBinding is missing"
[[ "$(count ExternalSecret macos-qemu-hook-osk)" == "0" ]] || fail "unused OSK ExternalSecret should be removed (VirtualSMC replaces isa-applesmc)"
[[ "$(count MutatingAdmissionPolicy kubevirt-macos-hook-osk-env)" == "0" ]] || fail "unused OSK env MutatingAdmissionPolicy should be removed"
[[ "$(count MutatingAdmissionPolicyBinding kubevirt-macos-hook-osk-env)" == "0" ]] || fail "unused OSK env MutatingAdmissionPolicyBinding should be removed"

pinned_sidecar='quay.io/kubevirt/sidecar-shim:v1.10.0@sha256:93d211a7de2a1e47a45da63ec8ea93ef8e84ae2fb6bf2de07f310e7093fa6891'
sidecar_expr="$(yq ea -r 'select(.kind == "MutatingAdmissionPolicy" and .metadata.name == "kubevirt-macos-hook-sidecar") | .spec.mutations[0].applyConfiguration.expression' "${MANIFEST}")"
grep -qF 'hooks.kubevirt.io/hookSidecars' <<<"${sidecar_expr}" || fail "kubevirt-macos-hook-sidecar must inject hooks.kubevirt.io/hookSidecars"
grep -qF "${pinned_sidecar}" <<<"${sidecar_expr}" || fail "kubevirt-macos-hook-sidecar must pin sidecar-shim by digest"
grep -qF 'macos-qemu-hook' <<<"${sidecar_expr}" || fail "kubevirt-macos-hook-sidecar must reference ConfigMap macos-qemu-hook"


vap_file="${ROOT_DIR}/components/kubevirt/operator/hook-sidecar-policy.yaml"
vap_expr="$(yq ea -r 'select(.kind == "ValidatingAdmissionPolicy" and .metadata.name == "kubevirt-restrict-hook-sidecars") | .spec.validations[0].expression' "${vap_file}")"
grep -qF "object.metadata.namespace == 'actions-runners'" <<<"${vap_expr}" || fail "kubevirt-restrict-hook-sidecars must restrict sidecars to actions-runners"
grep -qF "${pinned_sidecar}" <<<"${vap_expr}" || fail "kubevirt-restrict-hook-sidecars must allow only the pinned sidecar-shim digest"
grep -qF 'macos-qemu-hook' <<<"${vap_expr}" || fail "kubevirt-restrict-hook-sidecars must allow only macos-qemu-hook ConfigMap"
[[ "$(yq ea -r 'select(.kind == "ValidatingAdmissionPolicy" and .metadata.name == "kubevirt-restrict-hook-sidecars") | .metadata.annotations["argocd.argoproj.io/sync-wave"]' "${vap_file}")" == "-1" ]] || fail "kubevirt-restrict-hook-sidecars policy must apply in sync-wave -1 before kubevirt-cr"
[[ "$(yq ea -r 'select(.kind == "ValidatingAdmissionPolicyBinding" and .metadata.name == "kubevirt-restrict-hook-sidecars") | .metadata.annotations["argocd.argoproj.io/sync-wave"]' "${vap_file}")" == "-1" ]] || fail "kubevirt-restrict-hook-sidecars binding must apply in sync-wave -1 before kubevirt-cr"

hook_script="${MANIFEST}.onDefineDomain"
yq ea -r 'select(.kind == "ConfigMap" and .metadata.name == "macos-qemu-hook") | .data.onDefineDomain' "${MANIFEST}" >"${hook_script}"
if grep -qF '$' "${hook_script}"; then
    fail "macos-qemu-hook script must not contain dollar signs (setenv-cmp-plugin envsub mangles them)"
fi
chmod +x "${hook_script}"
sample_domain='<domain xmlns:qemu="http://libvirt.org/schemas/domain/qemu/1.0" type="kvm"><name>test</name><devices><controller type="pci" index="1" model="pcie-root-port"><address type="pci" domain="0x0000" bus="0x0" slot="0x07" function="0x0"/></controller><controller type="usb" index="0" model="qemu-xhci"><address type="pci" domain="0x0000" bus="0x05" slot="0x00" function="0x0"/></controller><interface type="ethernet"><model type="virtio-non-transitional"/><address type="pci" domain="0x0000" bus="0x01" slot="0x00" function="0x0"/></interface><input type="tablet" bus="usb"/><input type="keyboard" bus="ps2"/></devices><qemu:commandline><qemu:arg value="-smbios"/><qemu:arg value="type=2"/><qemu:arg value="-cpu"/><qemu:arg value="Haswell-noTSX,kvm=on"/></qemu:commandline></domain>'
rendered_xml="$("${hook_script}" --vmi '{}' --domain "${sample_domain}")"
rendered_twice="$("${hook_script}" --vmi '{}' --domain "${rendered_xml}")"
python3 -c '
import sys, xml.etree.ElementTree as ET
for xml_str in sys.argv[1:]:
    root = ET.fromstring(xml_str)
    ns = {"qemu": "http://libvirt.org/schemas/domain/qemu/1.0"}
    args = [el.attrib["value"] for el in root.findall("qemu:commandline/qemu:arg", ns)]
    assert not any("isa-applesmc" in a for a in args), args
    assert args.count("type=2") == 1, args
    assert args.count("ICH9-LPC.acpi-pci-hotplug-with-bridge-support=off") == 1, args
    cpu_args = [a for a in args if a.startswith("Haswell-noTSX,")]
    assert len(cpu_args) == 1 and "stepping=3" in cpu_args[0], args
    usb = root.find("./devices/controller[@type=\"usb\"][@index=\"0\"]")
    assert usb is not None and usb.attrib.get("model") == "qemu-xhci", xml_str
    usb_addr = usb.find("address")
    assert usb_addr is not None and usb_addr.attrib.get("bus") == "0x00", xml_str
    assert usb_addr.attrib.get("slot") != "0x07", xml_str
    iface = root.find("./devices/interface")
    assert iface is not None and iface.find("model").attrib.get("type") == "virtio", xml_str
    iface_addr = iface.find("address")
    assert iface_addr is not None and iface_addr.attrib.get("bus") == "0x00", xml_str
    assert iface_addr.attrib.get("slot") not in ("0x07", usb_addr.attrib.get("slot")), xml_str
    usb_kbds = root.findall("./devices/input[@type=\"keyboard\"][@bus=\"usb\"]")
    assert len(usb_kbds) == 1, xml_str
assert sys.argv[1] == sys.argv[2], "hook output must be idempotent"
' "${rendered_xml}" "${rendered_twice}" || fail "macos-qemu-hook did not emit valid idempotent QEMU domain XML"
rm -f -- "${hook_script}"

[[ "$(count VirtualMachine macos-runner)" == "1" ]] || fail "macOS runner VM template is missing"
[[ "$(yq ea -r 'select(.kind == "VirtualMachine" and .metadata.name == "macos-runner") | .metadata.annotations."argocd.argoproj.io/ignore-healthcheck"' "${MANIFEST}")" == "true" ]] || fail "stopped runner template must not suspend ArgoCD application health"
[[ "$(yq ea -r 'select(.kind == "VirtualMachine" and .metadata.name == "macos-runner") | .spec.runStrategy' "${MANIFEST}")" == "Manual" ]] || fail "macOS runner VM template must remain manual"
[[ "$(yq ea -r 'select(.kind == "VirtualMachine" and .metadata.name == "macos-runner") | .spec.dataVolumeTemplates[0].spec.source.pvc.name' "${MANIFEST}")" == "macos-runner-base" ]] || fail "macOS runner VM template must clone macos-runner-base"
[[ "$(yq ea -r 'select(.kind == "VirtualMachine" and .metadata.name == "macos-runner") | .spec.template.spec.nodeSelector."cpu-feature.node.kubevirt.io/avx2"' "${MANIFEST}")" == "true" ]] || fail "macOS runner VM must pin to AVX2 nodes"
[[ "$(yq ea -r 'select(.kind == "VirtualMachine" and .metadata.name == "macos-runner") | .spec.template.spec.domain.devices.disks[] | select(.name == "runner-info") | .cdrom.bus' "${MANIFEST}")" == "sata" ]] || fail "runner-info must be attached as a SATA CD-ROM for macOS"
[[ "$(yq ea -r 'select(.kind == "VirtualMachine" and .metadata.name == "macos-runner") | .spec.template.spec.volumes[] | select(.name == "opencore") | .ephemeral.persistentVolumeClaim.claimName' "${MANIFEST}")" == "macos-opencore" ]] || fail "runner opencore must use an ephemeral CoW overlay over macos-opencore"
[[ "$(yq ea -r 'select(.kind == "VirtualMachine" and .metadata.name == "macos-runner") | .spec.template.spec.volumes[] | select(.name == "opencore") | .ephemeral.persistentVolumeClaim.readOnly // "false"' "${MANIFEST}")" == "false" ]] || fail "opencore Filesystem PVC must not set readOnly (virt-handler chown fails with EROFS)"
[[ "$(yq ea -r '.spec.template.spec.volumes[] | select(.name == "opencore") | .ephemeral.persistentVolumeClaim.claimName' "${COMPONENT}/builder/macos-builder-vm.yaml")" == "macos-opencore" ]] || fail "builder opencore must use an ephemeral CoW overlay over macos-opencore"
[[ "$(yq ea -r '.spec.template.spec.volumes[] | select(.name == "opencore") | .ephemeral.persistentVolumeClaim.readOnly // "false"' "${COMPONENT}/builder/macos-builder-vm.yaml")" == "false" ]] || fail "builder opencore Filesystem PVC must not set readOnly"
[[ "$(yq ea -r '.spec.template.spec.volumes[] | select(.name == "recovery") | .ephemeral.persistentVolumeClaim.claimName' "${COMPONENT}/builder/macos-builder-vm.yaml")" == "macos-recovery" ]] || fail "builder recovery must use an ephemeral CoW overlay over macos-recovery"
[[ "$(yq ea -r '.spec.template.spec.volumes[] | select(.name == "recovery") | .ephemeral.persistentVolumeClaim.readOnly // "false"' "${COMPONENT}/builder/macos-builder-vm.yaml")" == "false" ]] || fail "builder recovery Filesystem PVC must not set readOnly"

[[ "$(count AutoscalingRunnerSet kubevirt-macos)" == "1" ]] || fail "ARC macOS runner scale set is missing"
[[ "$(yq ea -r 'select(.kind == "AutoscalingRunnerSet" and .metadata.name == "kubevirt-macos") | .spec.minRunners' "${MANIFEST}")" == "0" ]] || fail "runner scale set must have minRunners zero"
[[ "$(yq ea -r 'select(.kind == "AutoscalingRunnerSet" and .metadata.name == "kubevirt-macos") | .spec.maxRunners' "${MANIFEST}")" == "1" ]] || fail "runner scale set must have maxRunners one"
[[ "$(yq ea -r 'select(.kind == "AutoscalingRunnerSet" and .metadata.name == "kubevirt-macos") | .spec.githubConfigUrl' "${MANIFEST}")" == "https://github.com/Vikaspogu/t3code" ]] || fail "macOS runner scale set must target t3code"
[[ "$(yq ea -r 'select(.kind == "AutoscalingRunnerSet" and .metadata.name == "kubevirt-macos") | .spec.template.spec.serviceAccountName' "${MANIFEST}")" == "kubevirt-actions-runner" ]] || fail "runner scale set must use the dedicated ServiceAccount"
[[ "$(yq ea -r 'select(.kind == "AutoscalingRunnerSet" and .metadata.name == "kubevirt-macos") | .spec.template.spec.containers[] | select(.name == "runner") | .env[] | select(.name == "KUBEVIRT_VM_TEMPLATE") | .value' "${MANIFEST}")" == "macos-runner" ]] || fail "runner scale set must target macos-runner template"
[[ "$(yq ea -r 'select(.kind == "AutoscalingRunnerSet" and .metadata.name == "kubevirt-macos") | .spec.template.spec.containers[] | select(.name == "runner") | .env[] | select(.name == "KAR_WAIT_TIMEOUT") | .value' "${MANIFEST}")" == "90m" ]] || fail "runner wait timeout must match release-orbit 90m timeout"
[[ "$(yq ea -r 'select(.kind == "AutoscalingRunnerSet" and .metadata.name == "kubevirt-macos") | .spec.template.metadata.annotations."descheduler.alpha.kubernetes.io/prefer-no-eviction"' "${MANIFEST}")" == "true" ]] || fail "macOS runner pods must opt out of descheduler eviction"
[[ "$(yq ea -r 'select(.kind == "AutoscalingRunnerSet" and .metadata.name == "kubevirt-macos") | .spec.listenerTemplate.metadata.annotations."descheduler.alpha.kubernetes.io/prefer-no-eviction"' "${MANIFEST}")" == "true" ]] || fail "macOS runner listener pods must opt out of descheduler eviction"

[[ "$(yq ea -r '.applications."arc-kubevirt-macos-runner".annotations."argocd.argoproj.io/sync-wave"' "${APPLICATIONS}")" == "34" ]] || fail "macOS runner scale-set ArgoCD application must sync after the controller"

runner_storage="$(yq ea -r 'select(.kind == "VirtualMachine" and .metadata.name == "macos-runner") | .spec.dataVolumeTemplates[0].spec.storage.resources.requests.storage' "${MANIFEST}")"
[[ "$(yq ea -r '.metadata.name' "${COMPONENT}/builder/macos-runner-build-pvc.yaml")" == "macos-runner-build" ]] || fail "builder PVC must stage onto macos-runner-build"
[[ "$(yq ea -r '.metadata.namespace' "${COMPONENT}/builder/macos-runner-build-pvc.yaml")" == "actions-runners" ]] || fail "builder PVC must live in actions-runners"
[[ "$(yq ea -r '.spec.volumeMode' "${COMPONENT}/builder/macos-runner-build-pvc.yaml")" == "Block" ]] || fail "builder PVC must use volumeMode Block for Ceph RBD csi-clone"
[[ "$(yq ea -r '.spec.storageClassName' "${COMPONENT}/builder/macos-runner-build-pvc.yaml")" == "ceph-block" ]] || fail "builder PVC must use ceph-block"
[[ "$(yq ea -r '.spec.accessModes[0]' "${COMPONENT}/builder/macos-runner-build-pvc.yaml")" == "ReadWriteOnce" ]] || fail "builder PVC must use ReadWriteOnce"
[[ "$(yq ea -r '.spec.resources.requests.storage' "${COMPONENT}/builder/macos-runner-build-pvc.yaml")" == "${runner_storage}" ]] || fail "builder PVC size must match macos-runner DataVolumeTemplate (${runner_storage})"
[[ "$(yq ea -r '.spec.template.spec.volumes[] | select(.name == "rootdisk") | .persistentVolumeClaim.claimName' "${COMPONENT}/builder/macos-builder-vm.yaml")" == "macos-runner-build" ]] || fail "macos-builder VM must mount macos-runner-build"
[[ "$(yq ea -r '.metadata.namespace' "${COMPONENT}/builder/macos-runner-base-dv.yaml")" == "actions-runners" ]] || fail "macos-runner-base DataVolume must live in actions-runners"
[[ "$(yq ea -r '.spec.source.pvc.name' "${COMPONENT}/builder/macos-runner-base-dv.yaml")" == "macos-runner-build" ]] || fail "macos-runner-base DataVolume must clone macos-runner-build"
[[ "$(yq ea -r '.spec.source.pvc.namespace' "${COMPONENT}/builder/macos-runner-base-dv.yaml")" == "actions-runners" ]] || fail "macos-runner-base DataVolume source must live in actions-runners"
[[ "$(yq ea -r '.spec.storage.volumeMode' "${COMPONENT}/builder/macos-runner-base-dv.yaml")" == "Block" ]] || fail "macos-runner-base DataVolume must use volumeMode Block"
[[ "$(yq ea -r '.spec.storage.storageClassName' "${COMPONENT}/builder/macos-runner-base-dv.yaml")" == "ceph-block" ]] || fail "macos-runner-base DataVolume must use ceph-block"
[[ "$(yq ea -r '.spec.storage.accessModes[0]' "${COMPONENT}/builder/macos-runner-base-dv.yaml")" == "ReadWriteOnce" ]] || fail "macos-runner-base DataVolume must use ReadWriteOnce"
[[ "$(yq ea -r '.spec.storage.resources.requests.storage' "${COMPONENT}/builder/macos-runner-base-dv.yaml")" == "${runner_storage}" ]] || fail "macos-runner-base DataVolume size must match macos-runner DataVolumeTemplate (${runner_storage})"

printf 'PASS: ARC KubeVirt macOS runner template, hook policy, scale set, and ArgoCD registration render correctly\n'
