# GPU sharing 實驗 Demo 指引

本指引用於展示簡報中的實驗流程與結果。正式數據來自 **RTX 4080 SUPER 原生 Linux + K3s**；WSL2 RTX 4050 可用來演示腳本和收集流程，但不能拿來重現簡報中的正式數值。MPS demo 必須使用已驗證的原生 Linux GPU 主機，專案腳本會拒絕在 WSL 執行 MPS。

## Demo 建議順序

1. 確認 GPU、K3s、 workload image 都可用。
2. 展示 MPS client 驗收證據。
3. 比較 exclusive、time-slicing、MPS r=4 的 batch 1 throughput 與延遲。
4. 固定兩個 Pod，比較 MPS r=4 和 r=2，說明 replicas 上限的影響。
5. 用 eBPF sync-only 追蹤 exclusive、time-slicing、MPS 的 CUDA 同步等待。
6. 選做算力 hog 隔離展示；顯存 OOM 和非法 CUDA 存取用已收集結果說明。
7. 有剩餘時間時，展示動態 batching 的請求 throughput、延遲與整卡 GPU 取樣。

不含 eBPF 的 scaling demo 約需 5–8 分鐘，視模式切換與 Pod 啟動時間而定；eBPF sync-only 三組條件再加約 3–5 分鐘。Dynamic batching 精簡展示約需 2–4 分鐘。正式 147 次實驗矩陣很耗時，不適合現場完整重跑。

## 1. 前置檢查

在 RTX 4080 SUPER 原生 Linux 主機的專案目錄執行：

```bash
cd ~/k8s-GPU-project
sudo -v
nvidia-smi
sudo k3s kubectl get nodes -o wide
sudo k3s ctr images ls -q | grep -Fx 'docker.io/library/gpu-bench:0.1'
```

確認 GPU 型號正確、K3s node 為 `Ready`、image 查得到。若 image 不存在，先照 README 的 workload build/import 步驟處理；不要在 demo 開始時才下載數 GB 的基底 image。

確認沒有上一輪留下的 GPU Pod：

```bash
sudo k3s kubectl get pods -A -o wide
sudo k3s kubectl get pods -n gpu-lab -l app=gpu-bench
```

若看到本專案上一輪的 `gpu-bench-*`，先確認是自己的 demo Pod，再刪除：

```bash
sudo k3s kubectl delete pods -n gpu-lab -l app=gpu-bench --wait=true
```

切換 sharing mode 前必須先清掉 GPU Pod；`scripts/03-mode.sh` 會在仍有 GPU Pod 時停止，避免在工作負載執行中換模式。

## 2. 展示 MPS 確實生效

先切換為 MPS r=4，再用兩個 Pod 做驗收：

```bash
bash scripts/03-mode.sh mps
bash scripts/07-mps-verify.sh 2
```

指出輸出目錄（`validation/mps-verify-<時間>/`）中的三項證據：

1. `server-log.txt` 有兩個 MPS client 的 `ACTIVE` 狀態。
2. `pod-mps-env.txt` 顯示兩個 Pod 都有 `CUDA_MPS_PIPE_DIRECTORY`。
3. `nvidia-smi.txt` 中可看到 MPS server 與 MPS client 的程序型態 `M+C`。

這些證據表示 server 端看見並啟用 client、Pod 有 MPS 通訊管道設定，而且 GPU 程序型態符合 MPS。它們可驗收 MPS client 確實運作；本身不代表 kernel 一定同時執行，也不提供 SM occupancy。

`04-smoke.sh` 會保留已完成的 smoke Pods，因此切換模式前要刪除它們：

```bash
sudo k3s kubectl delete pods -n gpu-lab -l app=gpu-smoke --wait=true
```

## 3. 比較 batch 1 的 Pod scaling

建立新的結果目錄與 CSV。每次 benchmark 固定暖機 20 秒、量測 30 秒，且各 Pod 對齊開始時間：

```bash
DEMO="results/demo-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DEMO"
OUT="$DEMO/scaling-batch1.csv"

bench() {
  local count=$1
  BATCH_SIZE=1 DURATION=30 WARMUP=20 START_DELAY=30 OUT="$OUT" \
    bash scripts/09-run-workload.sh resnet18-infer "$count"
}
```

先跑 exclusive 單 Pod 基準：

```bash
bash scripts/03-mode.sh exclusive
bench 1
```

再跑 time-slicing 的 1、2、4 Pods：

```bash
bash scripts/03-mode.sh time-slicing
bench 1
bench 2
bench 4
```

再跑 MPS r=4 的 1、2、4 Pods：

```bash
bash scripts/03-mode.sh mps
bench 1
bench 2
bench 4
```

每次 `09-run-workload.sh` 完成後會收集 Pod log、寫入 CSV 並刪除 benchmark Pods；請等它結束再切下一個模式。查看結果：

```bash
column -s, -t "$OUT" | less -S
find results/raw -maxdepth 2 -type f -mmin -20 | sort
```

解說時看兩項：所有 Pod 的 throughput 合計，以及各 Pod 的 p50/p99 latency。batch 1、4 Pods 時，簡報中的正式結果是 time-slicing 合計 throughput 約 −1.0%、每 Pod p50 從 0.54 增至 2.20 ms；MPS r=4 合計 throughput 約 +72.4%、p50 為 1.26 ms。這些是簡報正式實驗的參考值；現場短跑可能因溫度、GPU clock、主機負載與重複次數而不同。

## 4. Demo 自製 eBPF 工具

eBPF demo 用主機上的 `bpftrace` uprobe/uretprobe 追蹤 CUDA Driver API，並依 container cgroup 對應到 Pod。建議先跑 **sync-only**，它只追蹤 CUDA 同步 API，額外 overhead 較低；不要把 profiling 中的 throughput 當成未 profiling 正式數據。

### 前置檢查

```bash
uname -a
stat -fc %T /sys/fs/cgroup
command -v bpftrace
sudo -v
sudo -n true
bash scripts/12-ebpf-trace.sh --probe
```

`stat` 預期顯示 `cgroup2fs`；`--probe` 應列出可用 CUDA Driver API symbols。若 bpftrace、cgroup v2、核心 uprobe/BPF 支援或 sudo 權限不符，工具會停止。WSL2 是否能跑取決於該 WSL kernel 與權限是否通過以上檢查；不能通過時，就展示已收集的 RTX 4080 SUPER 結果，不要略過錯誤或把 WSL 結果標成正式數據。

### 執行同步等待比較

`09-run-workload.sh` 會在 benchmark Pods 建立後啟動追蹤，保存 Pod/cgroup 對照，量測結束後停止 bpftrace 並整理 CSV。每次條件跑一輪：

```bash
ebpf_bench() {
  local mode=$1 count=$2
  bash scripts/03-mode.sh "$mode"
  EBPF=1 EBPF_SCOPE=sync BATCH_SIZE=1 DURATION=30 WARMUP=20 START_DELAY=30 \
    OUT="$DEMO/ebpf-sync-batch1.csv" \
    bash scripts/09-run-workload.sh resnet18-infer "$count"
}

ebpf_bench exclusive 1
ebpf_bench time-slicing 4
ebpf_bench mps 4
```

每輪結束後 `09-run-workload.sh` 會刪除 benchmark Pods，因此可以安全切換下一種模式。`mps` 只在已驗證的原生 Linux MPS 主機執行；若只想展示 eBPF，不需要重新量整套結果，也可只挑 `exclusive 1` 和 `time-slicing 4`，再搭配已保存的 MPS 結果。

輸出包括 benchmark CSV，以及每輪 `results/raw/<run>/ebpf/` 下的 `trace.raw`、`trace.bt`、`symbols.csv`、`cgroups.csv`、`trace.csv`、`summary.csv` 和 `pod-summary.csv`。找最近的 Pod 摘要：

```bash
find results/raw -path '*/ebpf/pod-summary.csv' -mmin -30 -print
```

展示 `pod-summary.csv` 中各 Pod 的同步呼叫比例和等待時間，再連同 benchmark CSV 的 throughput／latency 解讀。簡報正式結果是 batch 1、4 Pods 的同步等待比例：time-slicing 75.1%、MPS r=4 57.4%、exclusive 4.6%。現場一輪只適合演示工具流程，不能替代正式三輪平均。

### 可選：展示 launch 與 memory API 呼叫

要看 `cuLaunchKernel`、memory allocation/free 等 API 次數，將 scope 改為 `all` 並另存一份 CSV：

```bash
bash scripts/03-mode.sh time-slicing
EBPF=1 EBPF_SCOPE=all BATCH_SIZE=1 DURATION=30 WARMUP=20 START_DELAY=30 \
  OUT="$DEMO/ebpf-all-batch1.csv" \
  bash scripts/09-run-workload.sh resnet18-infer 4
```

`all` 掛載的 probe 較多，會明顯拖慢 workload；適合展示 API 呼叫統計，不適合把這輪 throughput 與未掛 probe 的數字當成公平效能比較。需要量正式效能時用未啟用 eBPF 的 benchmark；需要同步等待時用 `sync` scope。

若腳本中斷，先查看最新 `results/raw/*/ebpf/status` 與 `bpftrace.stderr`，再檢查是否有殘留：

```bash
pgrep -a bpftrace || echo 'no bpftrace process'
sudo k3s kubectl get pods -n gpu-lab -l app=gpu-bench
```

先保存診斷 log，再清除本次殘留 benchmark Pods；不要用 `timeout` 強制結束 bpftrace。正常情況下腳本會自動送 SIGINT、收尾並確認 bpftrace 已停止。

## 5. 比較 MPS r=4 和 r=2

為了只看兩 Pod 時 MPS replicas 上限的差異，維持 batch 1、兩個 Pod，其餘參數不變：

```bash
bash scripts/03-mode.sh mps
bench 2

bash scripts/03-mode.sh mps-r2
bench 2
```

`mps` 提供 4 份配額，client 約受 25% active-thread 上限；`mps-r2` 提供 2 份配額，client 約受 50% 上限。簡報正式結果中，兩 Pod 的 MPS r=2 throughput 比 r=4 高 50.8%，但可排程份數也從 4 降為 2。這是該 workload 和 GPU 上的觀察，不應直接當成所有模型的固定比例。

## 6. 算力 hog 隔離（選做）

這項展示讓 Pod 1 持續做矩陣乘法，其他 Pod 跑 ResNet-18 推論。使用 batch 32、兩個 Pod；每次模式切換前確認上一輪 Pods 已清理：

```bash
bash scripts/03-mode.sh time-slicing
BATCH_SIZE=32 DURATION=30 WARMUP=20 START_DELAY=30 OUT="$DEMO/compute-hog.csv" \
  bash scripts/09-run-workload.sh resnet18-infer 2 --hog

bash scripts/03-mode.sh mps
BATCH_SIZE=32 DURATION=30 WARMUP=20 START_DELAY=30 OUT="$DEMO/compute-hog.csv" \
  bash scripts/09-run-workload.sh resnet18-infer 2 --hog

bash scripts/03-mode.sh mps-r2
BATCH_SIZE=32 DURATION=30 WARMUP=20 START_DELAY=30 OUT="$DEMO/compute-hog.csv" \
  bash scripts/09-run-workload.sh resnet18-infer 2 --hog
```

對照正常鄰居的 throughput 與 p99 latency。簡報中 2 Pods 鄰居 throughput 相對正常鄰居的結果為：time-slicing −4.6%、MPS r=4 +2.8%、MPS r=2 +11.5%。hog 會增加 GPU 負載，請只在無其他 GPU 工作的 demo 主機執行。

### 顯存 hog 與錯誤隔離

簡報中的 15,000 MiB memory hog 會讓 time-slicing 鄰居 OOM；在 MPS 下 hog 自身受 client 顯存上限而 OOM。`09-run-workload.sh` 遇到預期 OOM 會非零結束並保留 Pod 供診斷，需人工檢查與清理。非法 GPU memory access 更會讓 MPS client 的鄰居一起失敗。這兩項不建議在一般現場 demo 主機即時觸發；展示已重複三次的正式 log/表格即可：

```bash
column -s, -t results/memory-isolation-4080s.csv | less -S
column -s, -t results/fault-isolation-4080s.csv | less -S
```

若在專用測試主機重跑後遇到 OOM，先保存 log，再只刪除本次實驗的 Pod：

```bash
sudo k3s kubectl get pods -n gpu-lab -o wide
sudo k3s kubectl delete pods -n gpu-lab -l app=gpu-bench --wait=true
```

不要在 MPS fault injection 後直接開始正式 benchmark；先確認 MPS server/daemon 已恢復，再跑 `scripts/07-mps-verify.sh 2`。

## 7. 動態 batching（補充 demo）

動態 batching 是單 Pod HTTP 推論服務，在 exclusive 模式下改變最大 batch 和請求速率。用縮短參數做現場示範：

```bash
REPEATS=1 REQUEST_RATES="100 400" BATCH_SIZES="1 8" \
DURATION=10 CONCURRENCY=64 MAX_WAIT_MS=5 \
bash scripts/18-dynamic-batching.sh
```

腳本會切到 exclusive，建立服務、送請求、同步採樣整卡 GPU，完成後刪除服務 Pod。結果會寫在 `results/dynamic-batching-<時間>/`，查看：

```bash
cat results/dynamic-batching-<時間>/summary.md
```

比較 `max_batch=1` 與 `max_batch=8` 的完成 throughput、p50/p99、drop count、平均實際 batch size 和整卡 GPU 使用率。精簡 demo 只有一輪和兩個 offered rates，用於展示流程，不足以重現簡報的正式統計；正式簡報引用的是 RTX 4080 SUPER 完整實驗資料。

## 8. 收尾與結果保存

確認 demo Pods 已結束，恢復 exclusive 模式：

```bash
sudo k3s kubectl get pods -n gpu-lab -o wide
bash scripts/03-mode.sh exclusive
nvidia-smi
```

保留 `$DEMO` 目錄及腳本自動建立的 `results/raw/`、`validation/`、`results/dynamic-batching-*/`。不要把 WSL RTX 4050 的探索結果和 RTX 4080 SUPER 正式數據合併計算；報告和畫面上要標示 GPU、環境、batch、Pod 數、模式與重複次數。

## 現場說明重點

- `nvidia-smi` 是整卡使用率，不能分解成每 Pod SM 使用率，也不能單獨代表有效 throughput。
- MPS r=4/r=2 的 active-thread 與記憶體上限不同；說明 throughput 時要交代 replicas。
- eBPF 追蹤 CUDA API 和同步等待，不是 GPU 內部 kernel 排程或 SM occupancy。若要展示 eBPF，使用已完成的 `results/ebpf-sync-summary-4080s.csv`，不要在此縮短 demo 中混入 profiling overhead。
- `scripts/11-run-matrix.sh` 是正式完整矩陣，預設耗時很長；現場使用本指引的精簡條件，並將結果標作 demo run。
