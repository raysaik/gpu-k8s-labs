# Week 1: one GPU, one node, GPU Operator on k0s

Goal: get a single consumer GPU usable from Kubernetes through the NVIDIA GPU Operator, prove it works, and understand each moving part before sharing it in week 2.

```mermaid
flowchart TB
    VM["KVM VM, RTX 3060 passthrough"]
    DRV["NVIDIA driver 580 on the host"]
    TK["Container toolkit: CDI specs and NRI plugin"]
    CTD["k0s containerd, config untouched"]
    DP["Device plugin: nvidia.com/gpu = 1"]
    POD["Pod requesting nvidia.com/gpu"]
    DCGM["DCGM exporter"]
    PROM["Prometheus"]
    GRAF["Grafana"]

    VM --> DRV --> TK -->|NRI| CTD --> DP -->|allocates| POD
    DRV -.-> DCGM -->|scrape| PROM --> GRAF
```

## Setup

| Layer | What | Version |
|---|---|---|
| VM | KVM guest, 3 vCPU, 24 GB RAM, 126 GB disk | Ubuntu 22.04.5, kernel 6.8.0-163 |
| GPU | NVIDIA GeForce RTX 3060, 12 GB, PCI passthrough (`00:07.0`) | not MIG capable |
| Driver | `nvidia-driver-580-server-open` from apt, on the host | 580.196.07 (CUDA 13.0) |
| Kubernetes | k0s, single node (`k0s install controller --single`) | v1.37.4+k0s.0, containerd 2.3.8 |
| GPU Operator | Helm chart `nvidia/gpu-operator` | v26.7.3 |
| Monitoring | Helm chart `kube-prometheus-stack` | 96.13.1 |

Operand versions pulled in by the operator: container toolkit v1.20.2, device plugin and GPU feature discovery v0.20.2, DCGM exporter 4.7.0-4.9.0.

- Node bootstrap: [`scripts/bootstrap.sh`](../scripts/bootstrap.sh)
- Operator values: [`values-gpu-operator.yaml`](values-gpu-operator.yaml) (chart defaults kept in [`values-default.yaml`](values-default.yaml) for diffing)
- Resulting ClusterPolicy: [`evidence/cluster-policy.yaml`](evidence/cluster-policy.yaml)

Revision 2 of the release only added `dcgmExporter.serviceMonitor.enabled=true` so Prometheus scrapes the exporter.

## Design choice

**Driver on the host.** The VM image already ships the driver, so `driver.enabled: false`. The operator does not build or load kernel modules; it only uses what is there. Trade-off: driver upgrades are an apt job on the node, not a Helm value.

**Toolkit managed by the operator, hooked in through NRI.** `toolkit.enabled: true` with `cdi.nriPluginEnabled: true`. The toolkit generates CDI specs under `/var/run/cdi/` and registers an NRI plugin on containerd's `/var/run/nri/nri.sock`. When the device plugin allocates a GPU to a container, the plugin injects the matching CDI devices at container creation.

**Not a k0s containerd drop-in.** The usual way to wire the toolkit into k0s is to have it write `/etc/k0s/containerd.d/nvidia.toml` and register an `nvidia` runtime. I tried that first and it broke the node on the next boot (see [Finding](#finding)). With NRI nothing is written into containerd's config at all:

- `/etc/k0s/containerd.toml` still starts with `# k0s_managed=true`
- `/etc/k0s/containerd.d/` is empty
- there is no `nvidia` RuntimeClass, and pods need no `runtimeClassName`

## Components

All in the `gpu-operator` namespace.

| Pod | What it does |
|---|---|
| `gpu-operator` | The controller: reconciles the ClusterPolicy into the daemonsets below. |
| `node-feature-discovery-master` / `-worker` / `-gc` | Labels the node with hardware facts (PCI vendor `10de`), which is how the operator knows the node has a GPU. |
| `gpu-feature-discovery` | Adds the `nvidia.com/*` labels: product, memory, driver and CUDA version, `mig.capable=false`, `gpu.sharing-strategy=none`. |
| `nvidia-container-toolkit-daemonset` | Installs the toolkit, generates the CDI specs and runs the NRI plugin that injects the GPU into containers. |
| `nvidia-device-plugin-daemonset` | Advertises `nvidia.com/gpu: 1` to the kubelet and hands out the device on allocation. |
| `nvidia-dcgm-exporter` | Exposes GPU metrics on `:9400/metrics`, scraped through its ServiceMonitor. |
| `nvidia-operator-validator` | Checks driver, toolkit and plugin in order; the other operands wait on it. |
| `nvidia-cuda-validator` | One-shot CUDA job started by the validator; `Completed` is the healthy state. |

Deployed but with zero pods on this node: `nvidia-mig-manager` (GPU is not MIG capable) and `nvidia-device-plugin-mps-control-daemon` (MPS not enabled). No driver daemonset, by design.

## What I proved

**1. A pod can run CUDA.** [`manifests/vectoradd.yaml`](manifests/vectoradd.yaml) requests `nvidia.com/gpu: 1` and runs NVIDIA's vector-add sample:

```
[Vector addition of 50000 elements]
Copy input data from the host memory to the CUDA device
CUDA kernel launch with 196 blocks of 256 threads
Copy output data from the CUDA device to the host memory
Test PASSED
```

**2. One GPU means one pod.** The node reports `nvidia.com/gpu: 1` in both capacity and allocatable, with `nvidia.com/gpu.replicas=1`. With [`gpu-hold-1`](manifests/gpu-hold.yaml) running, [`gpu-hold-2`](manifests/gpu-hold2.yaml) stays `Pending` and only schedules once `gpu-hold-1` is deleted. The GPU is an integer resource: no fractions, no overcommit. That is the limit week 2 is about.

> Evidence gap: the `Pending` event for `gpu-hold-2` was not saved. Re-run and keep `kubectl describe pod gpu-hold-2` under `evidence/`.

**3. Metrics move under load.** [`manifests/gpu-load.yaml`](manifests/gpu-load.yaml) multiplies two 8192x8192 matrices on the GPU for 10 minutes. Prometheus values for the run on 2026-12-31, 18:17 to 18:27 UTC:

| Metric | Idle | Under load |
|---|---|---|
| `DCGM_FI_DEV_GPU_UTIL_RATIO` | 0 | 1.0 (100%) |
| `DCGM_FI_DEV_FB_USED_BYTES` | 0 | 956,301,312 (912 MiB of 12 GiB) |
| `DCGM_FI_DEV_MEMORY_UTIL_RATIO` | 0 | 0.66 to 0.69 |
| `DCGM_FI_DEV_BOARD_POWER_WATTS` | 12 | 170 (the card's 170 W cap) |
| `DCGM_FI_DEV_GPU_TEMP_CELSIUS` | 34 | 64 |

Everything returns to idle within a minute of the pod finishing, apart from temperature, which takes about 8 minutes. Idle state: [`evidence/nvidia-smi.txt`](evidence/nvidia-smi.txt). Dashboard: [`manifests/grafana-dashboard.json`](manifests/grafana-dashboard.json).

Note the metric names: this exporter version uses unit-suffixed names (`_RATIO`, `_BYTES`, `_CELSIUS`, `_WATTS`). The older `DCGM_FI_DEV_GPU_UTIL` and `DCGM_FI_DEV_FB_USED` return nothing, and utilisation is 0 to 1, not 0 to 100.

## Finding

### The k0s drop-in incident

**Symptom.** On 2026-12-26 the VM booted and the cluster never came up. `k0scontroller` exited one second after every start and systemd restarted it every 10 seconds: 136 failed starts between 06:07 and 06:30 UTC. Each one logged:

```
level=error msg="Rejected: unsupported configuration version: expected 3, got 2"
  pre-flight-check="containerd:configSnippets/file:nvidia.toml"
  property=/etc/k0s/containerd.d/nvidia.toml
Error: pre-flight checks failed, check out `k0s sysinfo`
```

**Cause.** The evening before (2026-12-25 18:18 UTC) the first operator install had its toolkit pod write a drop-in into k0s's containerd snippet directory. The whole file was:

```toml
imports = ["/etc/containerd/conf.d/*.toml"]
version = 2
```

k0s v1.37 runs containerd 2.x and generates a `version = 3` config. Its pre-flight check rejects any snippet with a different version and refuses to start. The running cluster did not notice: containerd was restarted in place at 18:18 and carried on. The check only runs when k0s itself starts, so the fault stayed hidden until the next reboot. Because this is a single node, a failed pre-flight takes down the control plane too, so there was no `kubectl` to debug with.

**Recovery.** From the host, since the API was gone:

```bash
journalctl -u k0scontroller          # find the Rejected line
k0s sysinfo | grep -iE -B2 -A2 'fail|error'
mv /etc/k0s/containerd.d/nvidia.toml /root/nvidia.toml.broken
systemctl start k0scontroller
```

**Fix.** Stop writing containerd config. The operator was reinstalled on 2026-12-26 08:09 UTC with `cdi.nriPluginEnabled: true`, which injects GPUs through NRI and CDI instead of a runtime entry in containerd's config. `/etc/k0s/containerd.d/` has been empty since, and the node has come back cleanly from four reboots.

**Lessons.**

- A config change that only gets validated at startup is not tested until you restart. After touching anything under `/etc/k0s/`, run `k0s sysinfo` or restart k0s on purpose, while you are still looking at it.
- `scripts/bootstrap.sh` says the operator "adds nvidia.toml" to `containerd.d/`. With the NRI setup that is no longer true, and an empty directory is the healthy state.

### Could a pod that did not request a GPU see it?

No, in both cases tested.

| Pod | Setup | Result |
|---|---|---|
| [`no-gpu-busybox`](manifests/busybox.yaml) | no GPU request | `ls: /dev/nvidia*: No such file or directory` |
| [`no-gpu-envvar`](manifests/no-gpu-envvar.yaml) | no GPU request, CUDA image, `NVIDIA_VISIBLE_DEVICES=all` | `nvidia-smi: command not found`, no `/dev/nvidia*` |

The second one is the interesting case. When the NVIDIA runtime is containerd's default runtime, it reads `NVIDIA_VISIBLE_DEVICES` from the container's environment, so any pod can set `all` and get every GPU without the scheduler knowing. Here the stock `runc` is the only runtime, and devices are injected only for containers the device plugin allocated a GPU to, so the env var does nothing. This is a side benefit of the NRI design choice.

Not tested: a privileged pod, or one mounting `/dev` with a hostPath, can still reach the device nodes. That needs to be blocked by admission policy, not by the GPU stack.

## Next

Week 2: sharing. One pod per GPU wastes most of a 12 GB card (the load test used 912 MiB). Compare the ways to put several pods on it:

- **Time-slicing:** set `replicas` in the device plugin config so the node advertises more than one `nvidia.com/gpu`. No memory or fault isolation.
- **MPS:** the `mps-control-daemon` daemonset is already deployed and waiting for the `nvidia.com/mps.capable` label.
- **MIG:** not available on this card (`nvidia.com/mig.capable=false`), so theory only.

For each: what the node advertises, what a second pod sees, and what happens when one pod uses all the memory.
