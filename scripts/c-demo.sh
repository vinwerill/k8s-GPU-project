#!/usr/bin/env bash
# Recorded demo following docx demo-guideline steps 1-5 (optional steps 6-7 skipped).
# Short demo parameters; formal results come from the 3-repeat RTX 4080 SUPER data.
cd ~/Desktop/k8s-GPU-project || exit 1
DEMO=results/demo-$(date +%Y%m%d-%H%M%S)
mkdir -p "$DEMO"
OUT=$DEMO/scaling-batch1.csv
EOUT=$DEMO/ebpf-sync-batch1.csv
export DURATION=${DURATION:-15} WARMUP=${WARMUP:-10} START_DELAY=${START_DELAY:-20}
k() { sudo k3s kubectl "$@"; }
title() { printf '\n==================================================================\n  %s\n==================================================================\n' "$*"; sleep 3; }
say() { printf '>>> %s\n' "$*"; sleep 2; }
cmd() { printf '$ %s\n' "$*"; }
mode() { cmd "bash scripts/03-mode.sh $1"; bash scripts/03-mode.sh "$1" 2>&1 | grep -E 'PASS|ERROR|Failed'; }
show_rows() { tail -n "$2" "$1" | awk -F, '{printf "    %-13s pods=%s pod%s  throughput=%8.1f img/s  p50=%6.3f ms  p99=%6.3f ms\n", $1, $2, $7, $4, $5, $6}'; }
bench() {
  cmd "BATCH_SIZE=1 bash scripts/09-run-workload.sh resnet18-infer $1"
  BATCH_SIZE=1 OUT="$OUT" bash scripts/09-run-workload.sh resnet18-infer "$1" 2>&1 | grep -E 'Started|ERROR'
  show_rows "$OUT" "$1"
}
ebpf_bench() {
  cmd "EBPF=1 EBPF_SCOPE=sync BATCH_SIZE=1 bash scripts/09-run-workload.sh resnet18-infer $2"
  EBPF=1 EBPF_SCOPE=sync BATCH_SIZE=1 OUT="$EOUT" bash scripts/09-run-workload.sh resnet18-infer "$2" 2>&1 | grep -E 'Started|Tracing|ERROR'
  local d
  d=$(ls -td results/raw/*/ebpf | head -1)
  echo "$1 $2 $d" >> "$DEMO/ebpf-runs.txt"
  awk -F, 'NR>1{printf "    %-12s sync_wait_ratio=%5.1f%%  sync_avg=%8.1f us  launches=%s\n", $2, $13*100, $7/1000, $14}' "$d/pod-summary.csv"
}

sudo -n true || { echo "Run sudo -v and the keepalive loop before recording."; exit 1; }
[[ -z $(nvidia-smi --query-compute-apps=pid --format=csv,noheader) ]] || { echo "GPU busy; stop other GPU work first."; exit 1; }

title "GPU sharing on Kubernetes: demo run (RTX 4080 SUPER, native Linux + K3s)"
say "Demo parameters: batch 1, warm-up ${WARMUP} s, measure ${DURATION} s, Pods start together."
say "Formal numbers in the slides come from 3-repeat runs; this short run only shows the workflow."

title "Step 1. Pre-check: GPU, K3s node, workload image, no leftover Pods"
cmd "nvidia-smi --query-gpu=name,driver_version,memory.total --format=csv"
nvidia-smi --query-gpu=name,driver_version,memory.total --format=csv
cmd "sudo k3s kubectl get nodes"
k get nodes
cmd "sudo k3s ctr images ls -q | grep -Fx docker.io/library/gpu-bench:0.1"
sudo k3s ctr images ls -q | grep -Fx docker.io/library/gpu-bench:0.1
cmd "sudo k3s kubectl get pods -n gpu-lab"
k get pods -n gpu-lab 2>&1

title "Step 2. Prove MPS is really active (MPS r=4, two Pods)"
mode mps
cmd "bash scripts/07-mps-verify.sh 2"
bash scripts/07-mps-verify.sh 2 2>&1 | grep -E 'MPS client PASS|ERROR'
v=$(ls -td validation/mps-verify-* | head -1)
say "Evidence 1: MPS server log shows ACTIVE clients"
grep -h 'ACTIVE' "$v"/*.txt | head -2
say "Evidence 2: both Pods have CUDA_MPS_PIPE_DIRECTORY"
grep -h 'gpu-smoke' "$v"/*.txt | grep -F 'pipe' | head -2
say "Evidence 3: nvidia-smi shows the MPS server and M+C client processes"
grep -h -F -e 'M+C' -e 'mps-server' "$v"/*.txt | head -3
k delete pods -n gpu-lab -l app=gpu-smoke --wait=true >/dev/null

title "Step 3a. Pod scaling under MPS r=4 (1, 2, 4 Pods)"
for n in 1 2 4; do bench "$n"; done
title "Step 5a. eBPF sync-only trace under MPS r=4, 4 Pods"
ebpf_bench mps 4

title "Step 4. MPS r=4 vs r=2 with two Pods"
mode mps-r2
bench 2

title "Step 3b. Exclusive baseline (1 Pod) and eBPF trace"
mode exclusive
bench 1
ebpf_bench exclusive 1

title "Step 3c. Pod scaling under time-slicing (1, 2, 4 Pods) and eBPF trace"
mode time-slicing
for n in 1 2 4; do bench "$n"; done
ebpf_bench time-slicing 4

title "Summary of this demo run (formal 3-repeat results in brackets)"
python3 - "$OUT" "$DEMO/ebpf-runs.txt" <<'PY'
import csv, statistics, sys
rows = list(csv.DictReader(open(sys.argv[1])))
runs, i = {}, 0
while i < len(rows):
    n = int(rows[i]['n_workloads'])
    g = rows[i:i + n]
    i += n
    runs[(g[0]['mechanism'], n)] = (sum(float(x['throughput']) for x in g), statistics.mean(float(x['p50_ms']) for x in g))
base = runs.get(('exclusive', 1), (None,))[0]
formal = {('time-slicing', 4): '-1.0%, p50 2.20 ms', ('mps', 4): '+72.4%, p50 1.26 ms'}
print('Step 3: total throughput vs exclusive (batch 1)')
for key in [('exclusive', 1), ('time-slicing', 1), ('time-slicing', 2), ('time-slicing', 4), ('mps', 1), ('mps', 2), ('mps', 4)]:
    if key in runs:
        t, p50 = runs[key]
        rel = '%+6.1f%%' % ((t / base - 1) * 100) if base else ''
        print('    %-13s %d Pod(s): %8.1f img/s  %s  p50 %.3f ms   [%s]' % (key[0], key[1], t, rel, p50, formal.get(key, '')))
if ('mps', 2) in runs and ('mps-r2', 2) in runs:
    r4, r2 = runs[('mps', 2)][0], runs[('mps-r2', 2)][0]
    print('Step 4: two Pods, MPS r=2 vs r=4: %.1f vs %.1f img/s -> %+.1f%%   [+50.8%%]' % (r2, r4, (r2 / r4 - 1) * 100))
print('Step 5: eBPF sync-only, mean CUDA sync wait ratio per Pod')
ref = {'exclusive': '4.6%', 'time-slicing': '75.1%', 'mps': '57.4%'}
for line in open(sys.argv[2]):
    mode, n, d = line.split()
    p = list(csv.DictReader(open(d + '/pod-summary.csv')))
    w = statistics.mean(float(x['sync_wait_ratio']) for x in p) * 100
    print('    %-13s %s Pod(s): %5.1f%%   [%s]' % (mode, n, w, ref.get(mode, '')))
PY
mode exclusive >/dev/null
say "Raw logs, CSV and eBPF traces saved under $DEMO and results/raw/."
title "End of demo"
