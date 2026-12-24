#!/usr/bin/env bash
# Demo run following docx/demo-guideline.md in order: steps 1-5 plus the compute hog of step 6.
# Each experiment starts on a cleared screen and ends with its own summary (formal 3-repeat
# RTX 4080 SUPER values in brackets), so the recording can be cut per experiment.
# Usage: sudo -v, start a sudo keepalive loop, then: bash scripts/c-demo.sh
# Env: DURATION (15), WARMUP (10), START_DELAY (20). Needs a native Linux GPU host (MPS, eBPF).
# Recording used for the demo video: asciinema rec demo.cast -i 2
cd "$(dirname "$0")/.." || exit 1
DEMO=results/demo-$(date +%Y%m%d-%H%M%S)
mkdir -p "$DEMO"
export DURATION=${DURATION:-15} WARMUP=${WARMUP:-10} START_DELAY=${START_DELAY:-20}
k() { sudo k3s kubectl "$@"; }
title() { clear; printf '==================================================================\n  %s\n==================================================================\n' "$*"; sleep 3; }
say() { printf '>>> %s\n' "$*"; sleep 2; }
cmd() { printf '$ %s\n' "$*"; }
pause() { printf '\n'; sleep 4; }
mode() { cmd "bash scripts/03-mode.sh $1"; bash scripts/03-mode.sh "$1" 2>&1 | grep -E 'PASS|ERROR|Failed'; }
show_rows() { tail -n "$2" "$1" | awk -F, '{printf "    %-13s pods=%s pod%s %-15s throughput=%8.1f  p50=%7.3f ms  p99=%7.3f ms\n", $1, $2, $7, $3, $4, $5, $6}'; }
bench() {  # $1 csv, $2 pods, $3 batch, $4 optional --hog
  cmd "BATCH_SIZE=$3 bash scripts/09-run-workload.sh resnet18-infer $2 ${4:-}"
  BATCH_SIZE=$3 OUT="$1" bash scripts/09-run-workload.sh resnet18-infer "$2" ${4:+"$4"} 2>&1 | grep -E 'Started|ERROR'
  show_rows "$1" "$2"
}
ebpf_bench() {  # $1 mode label, $2 pods
  cmd "EBPF=1 EBPF_SCOPE=sync BATCH_SIZE=1 bash scripts/09-run-workload.sh resnet18-infer $2"
  EBPF=1 EBPF_SCOPE=sync BATCH_SIZE=1 OUT="$DEMO/ebpf-sync-batch1.csv" bash scripts/09-run-workload.sh resnet18-infer "$2" 2>&1 | grep -E 'Started|Tracing|ERROR'
  local d
  d=$(ls -td results/raw/*/ebpf | head -1)
  echo "$1 $2 $d" >> "$DEMO/ebpf-runs.txt"
  awk -F, 'NR>1{printf "    %-12s sync_wait_ratio=%5.1f%%  sync_avg=%8.1f us\n", $2, $13*100, $7/1000}' "$d/pod-summary.csv"
}

cat > "$DEMO/summary.py" <<'PY'
import csv, os, statistics, sys

def runs(path):
    if not os.path.exists(path):
        return []
    rows, out, i = list(csv.DictReader(open(path))), [], 0
    while i < len(rows):
        n = int(rows[i]['n_workloads'])
        out.append(rows[i:i + n])
        i += n
    return out

def total(g):
    return sum(float(x['throughput']) for x in g if x['workload'] != 'hog')

def victims(g):
    return [x for x in g if x['workload'] != 'hog']

kind, demo = sys.argv[1], sys.argv[2]
if kind in ('scaling', 'all'):
    formal = {('exclusive', 1): '', ('time-slicing', 1): '+0.7%', ('time-slicing', 2): '-1.2%',
              ('time-slicing', 4): '-1.0%, p50 2.20 ms', ('mps', 1): '-49.2%', ('mps', 2): '-3.4%',
              ('mps', 4): '+72.4%, p50 1.26 ms'}
    rs = {(g[0]['mechanism'], len(g)): g for g in runs(demo + '/scaling-batch1.csv')}
    base = total(rs[('exclusive', 1)]) if ('exclusive', 1) in rs else None
    print('Pod scaling, batch 1: total throughput vs exclusive   [formal]')
    for key, ref in formal.items():
        if key in rs:
            g = rs[key]
            rel = '%+6.1f%%' % ((total(g) / base - 1) * 100) if base else ''
            p50 = statistics.mean(float(x['p50_ms']) for x in g)
            print('    %-13s %d Pod(s): %8.1f img/s  %s  p50 %.3f ms%s' % (key[0], key[1], total(g), rel, p50,
                                                                         '   [%s]' % ref if ref else ''))
if kind in ('ebpf', 'all'):
    ref = {'exclusive': '4.6%', 'time-slicing': '75.1%', 'mps': '57.4%'}
    path = demo + '/ebpf-runs.txt'
    print('eBPF sync-only, batch 1: mean CUDA sync wait ratio per Pod   [formal]')
    for line in (open(path) if os.path.exists(path) else []):
        mode, n, d = line.split()
        p = list(csv.DictReader(open(d + '/pod-summary.csv')))
        w = statistics.mean(float(x['sync_wait_ratio']) for x in p) * 100
        print('    %-13s %s Pod(s): %5.1f%%   [%s]' % (mode, n, w, ref.get(mode, '')))
if kind in ('replicas', 'all'):
    rs = {g[0]['mechanism']: g for g in runs(demo + '/replicas-batch1.csv')}
    if 'mps' in rs and 'mps-r2' in rs:
        r4, r2 = total(rs['mps']), total(rs['mps-r2'])
        print('MPS replicas, 2 Pods, batch 1: r=2 %.1f vs r=4 %.1f img/s -> %+.1f%%   [+50.8%%]' % (r2, r4, (r2 / r4 - 1) * 100))
if kind in ('hog', 'all'):
    ref = {'time-slicing': '-4.6%', 'mps': '+2.8%', 'mps-r2': '+11.5%'}
    gs = runs(demo + '/compute-hog.csv')
    normal = {g[0]['mechanism']: g for g in gs if all(x['workload'] != 'hog' for x in g)}
    hog = {g[0]['mechanism']: g for g in gs if any(x['workload'] == 'hog' for x in g)}
    print('Compute hog, 2 Pods, batch 32: neighbor vs normal neighbor   [formal]')
    for m in ('time-slicing', 'mps', 'mps-r2'):
        if m in normal and m in hog:
            nv, hv = victims(normal[m]), victims(hog[m])
            nt = statistics.mean(float(x['throughput']) for x in nv)
            ht = statistics.mean(float(x['throughput']) for x in hv)
            np99 = max(float(x['p99_ms']) for x in nv)
            hp99 = max(float(x['p99_ms']) for x in hv)
            h = [x for x in hog[m] if x['workload'] == 'hog'][0]
            print('    %-13s neighbor %7.1f vs %7.1f img/s -> %+6.1f%%  p99 %.2f vs %.2f ms  (hog %.1f matmul/s)   [%s]'
                  % (m, ht, nt, (ht / nt - 1) * 100, hp99, np99, float(h['throughput']), ref[m]))
PY
summary() { printf '\n--- summary ---\n'; python3 "$DEMO/summary.py" "$1" "$DEMO"; pause; }

sudo -n true || { echo "Run sudo -v and the keepalive loop before recording."; exit 1; }
[[ -z $(nvidia-smi --query-compute-apps=pid --format=csv,noheader) ]] || { echo "GPU busy; stop other GPU work first."; exit 1; }

title "GPU sharing on Kubernetes: demo run (RTX 4080 SUPER, native Linux + K3s)"
say "Order follows docx/demo-guideline.md: 1 pre-check, 2 MPS proof, 3 Pod scaling, 4 eBPF, 5 MPS replicas, 6 compute hog."
say "Demo parameters: warm-up ${WARMUP} s, measure ${DURATION} s, Pods start together. Formal numbers are 3-repeat runs."
pause

title "1. Pre-check: GPU, K3s node, workload image, no leftover Pods"
cmd "nvidia-smi --query-gpu=name,driver_version,memory.total --format=csv"
nvidia-smi --query-gpu=name,driver_version,memory.total --format=csv
cmd "sudo k3s kubectl get nodes"
k get nodes
cmd "sudo k3s ctr images ls -q | grep -Fx docker.io/library/gpu-bench:0.1"
sudo k3s ctr images ls -q | grep -Fx docker.io/library/gpu-bench:0.1
cmd "sudo k3s kubectl get pods -n gpu-lab"
k get pods -n gpu-lab 2>&1
pause

title "2. Prove MPS is really active (MPS r=4, two Pods)"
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
pause

title "3. Pod scaling, batch 1: exclusive, time-slicing 1/2/4, MPS r=4 1/2/4"
mode exclusive
bench "$DEMO/scaling-batch1.csv" 1 1
mode time-slicing
for n in 1 2 4; do bench "$DEMO/scaling-batch1.csv" "$n" 1; done
mode mps
for n in 1 2 4; do bench "$DEMO/scaling-batch1.csv" "$n" 1; done
summary scaling

title "4. eBPF sync-only trace, batch 1: exclusive 1, time-slicing 4, MPS r=4 4 Pods"
cmd "uname -a"
uname -a
cmd "stat -fc %T /sys/fs/cgroup"
stat -fc %T /sys/fs/cgroup
cmd "command -v bpftrace"
command -v bpftrace
cmd "bash scripts/12-ebpf-trace.sh --probe"
bash scripts/12-ebpf-trace.sh --probe 2>&1 | grep -vE '^Saved symbol'
mode exclusive
ebpf_bench exclusive 1
mode time-slicing
ebpf_bench time-slicing 4
mode mps
ebpf_bench mps 4
summary ebpf

title "5. MPS replicas with two Pods, batch 1: r=4 vs r=2"
mode mps
bench "$DEMO/replicas-batch1.csv" 2 1
mode mps-r2
bench "$DEMO/replicas-batch1.csv" 2 1
summary replicas

title "6. Compute hog isolation, 2 Pods, batch 32: normal neighbor, then Pod 1 replaced by a hog"
for m in time-slicing mps mps-r2; do
  mode "$m"
  bench "$DEMO/compute-hog.csv" 2 32
  bench "$DEMO/compute-hog.csv" 2 32 --hog
done
summary hog

title "Summary of this demo run (formal 3-repeat results in brackets)"
python3 "$DEMO/summary.py" all "$DEMO"
bash scripts/03-mode.sh exclusive >/dev/null 2>&1
printf '\n'
say "Memory OOM and illegal-access fault isolation are shown from the collected 3-repeat results:"
cmd "column -s, -t results/memory-isolation-4080s.csv"
cut -d, -f1-7 results/memory-isolation-4080s.csv | column -s, -t
cmd "column -s, -t results/fault-isolation-4080s.csv"
cut -d, -f1-5 results/fault-isolation-4080s.csv | column -s, -t
say "Raw logs, CSV and eBPF traces saved under $DEMO and results/raw/."
pause
title "End of demo"
