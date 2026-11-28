# 网关压测与观测

两台 VM 使用同一份源码和编译设置。以下 IP 是测试示例。

| 主机 | 角色 |
| --- | --- |
| Windows | hey 发压，记录客户端资源，汇总结果 |
| 192.168.117.135 | C++ 网关 |
| 192.168.117.134 | 模拟上游 |

## 1. 编译和启动

在上游 VM 的仓库根目录启动服务。

~~~bash
make -C example
./example/build/http_server_test 8080 2
~~~

另开一个上游 SSH 窗口，从仓库根目录开始采样。threads4-c50-r1 表示 4 个网关工作线程、50 并发、第 1 轮。每轮换一个编号。

~~~bash
python3 bench/sample-linux.py --role upstream \
  --pid "$(pgrep -n -f '[h]ttp_server_test 8080')" \
  --run-id threads4-c50-r1 --out-root "$HOME/bench-results" --listen-port 8080
~~~

在网关 VM 的仓库根目录启动网关。tee 让事件同时显示在终端并写入文件。GATEWAY_METRICS_FILE 开启一个独立于 I/O 工作线程的采样线程。

~~~bash
run_id=threads4-c50-r1
run_dir="$HOME/bench-results/$run_id"
mkdir -p "$run_dir"
make -C proxy
GATEWAY_API_KEY=gw-test DEEPSEEK_API_KEY=provider-test \
  GATEWAY_METRICS_FILE="$run_dir/gateway-metrics.csv" \
  ./proxy/build/http_proxy_test 8081 8080 192.168.117.134 --threads 4 \
  2>&1 | tee "$run_dir/gateway-events.log"
~~~

另开一个网关 SSH 窗口，从仓库根目录开始采样。

~~~bash
python3 bench/sample-linux.py --role gateway \
  --pid "$(pgrep -n -x http_proxy_test)" \
  --run-id threads4-c50-r1 --out-root "$HOME/bench-results" \
  --listen-port 8081 --upstream-port 8080
~~~

Linux 脚本每秒记录进程 CPU、RSS 和各线程 CPU，每 5 秒额外记录 FD 和按端口统计的 TCP 连接。gateway-threads.csv 的 is_main 标出接入主线程，gw-metrics 是采样线程。TCP 统计范围是当前网络命名空间，适用于服务独占测试端口的环境。CPU 以一个逻辑核为 100%。测试结束后按 Ctrl+C 停止采样，已写出的行会保留。

## 2. Windows 发压和汇总

用 PowerShell 7 运行。HeyPath 填本机 hey.exe 的路径，Commit 填两台 VM 实际使用的提交号。VM 配置按实际填写。

~~~powershell
$env:GATEWAY_API_KEY = 'gw-test'
.\bench\run-windows.ps1 -HeyPath 'C:\path\to\hey.exe' -Target 'http://192.168.117.135:8081/healthz' -RunId threads4-c50-r1 -OutRoot "$PWD\bench-results" -Commit '<git-sha>' -GatewayWorkers 4 -UpstreamWorkers 2 -Concurrency 50 -Seconds 30 -GatewayVm '8 vCPU, 8 GiB' -UpstreamVm '4 vCPU, 4 GiB'
~~~

上游直连基线用 -DirectUpstream，目标改为 http://192.168.117.134:8080/healthz。此模式关闭连接复用。

Windows 输出 run.json、hey.txt、summary.csv、client-process.csv。测试结束后，把两台 VM 本轮目录的文件复制到 Windows 的同名目录。可以使用 Xshell 的文件传输，或者用已配置好 SSH 主机信任和认证的 OpenSSH。三端的 ts_ms 都是 Unix 毫秒时间戳，用 run.json 的 start_ts_ms 和 end_ts_ms 对齐。网关业务计数是进程自启动累计值，统计测试窗口时取差值。peak_pending_bytes 是单条下游连接观测到的最大待发字节数。

先用 10 并发跑一轮，确认采样与汇总能对上。比较网关 --threads 0、2、4 时，固定上游、请求、并发和测试时长。成功 QPS、P95、P99 和错误率以 summary.csv 为准。

## 3. 背压演示

用下面的程序替换模拟上游。它提供快速返回固定 16 MiB chunked 响应的 /stream。

~~~bash
python3 bench/stream-upstream.py --bind 192.168.117.134 --port 8080
~~~

重启网关时加 GATEWAY_TRACE_BACKPRESSURE=1，换一个 run_id。用 Windows 客户端限速读，比较两份文件的大小和 SHA-256。

~~~powershell
curl.exe -fsS http://192.168.117.134:8080/stream -o upstream.bin
curl.exe -fsS --limit-rate 1M -H 'Authorization: Bearer gw-test' http://192.168.117.135:8081/stream -o gateway.bin
Get-Item upstream.bin,gateway.bin | Select-Object Name,Length
Get-FileHash upstream.bin,gateway.bin -Algorithm SHA256
~~~

在 gateway-events.log 中看 backpressure_pause、backpressure_resume 和 pending_bytes，用 gateway-metrics.csv 的计数和峰值画图。另跑一轮，在暂停期间断开客户端，查看网关的取消事件和模拟上游的关闭事件。
