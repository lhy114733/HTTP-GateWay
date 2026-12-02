# HTTP-GateWay

一个用 C++17 实现的 HTTP/1.1 网关/反向代理，底层是手写的 muduo 风格 Reactor：

- `epoll` 水平触发，one loop per thread；
- `eventfd` 唤醒事件循环，时间轮管理非活跃连接；
- HTTP/1.1 增量解析，支持 `Content-Length`、chunked 响应和 EOF 定界 body；
- 异步上游请求、SSE/chunked 流式转发；
- 网关 Bearer 鉴权和 provider key 替换；
- 下游背压：高水位暂停上游读取，低水位恢复，硬上限直接中止；
- 通过 stunnel 接入 HTTPS 上游，C++ 进程本身只处理明文 HTTP。

## 架构

```text
client
  │  HTTP/1.1
  ▼
HttpServer / HttpServerSession
  │  鉴权、请求解析、keep-alive、串行处理
  ▼
ProxySession
  │  流式 body 转发、背压、上游生命周期
  ▼
HttpClient
  │  请求序列化、响应解析
  ▼
upstream / stunnel
```

下游连接支持 HTTP keep-alive；上游 `HttpClient` 当前是一条连接一个请求，不做连接池复用。

## 目录

```text
core/net/        Reactor、Eventloop、Poller、Channel、Connection、TcpServer/TcpClient
core/http/       HTTP codec、请求/响应 parser、writer、服务端/客户端适配
gateway/         网关配置和 Bearer 鉴权
proxy/           ProxySession、ProxyManager、背压和 metrics
example/         可运行的 HTTP server / proxy 示例
bench/           压测、资源采样和背压演示脚本
comm/            日志等公共工具
```

更细的 HTTP 解析说明见 [`core/http/README.md`](core/http/README.md)。

## 构建

依赖 Linux、C++17 编译器、`make` 和 pthread：

```bash
make -C example
make -C proxy
```

可选 ASAN 构建：

```bash
make -C proxy asan
```

## 快速开始

先启动一个模拟上游：

```bash
./example/build/http_server_test 8080
```

再启动网关：

```bash
GATEWAY_API_KEY=gw-test \
DEEPSEEK_API_KEY=provider-test \
./proxy/build/http_proxy_test 8081 8080
```

请求需要带上网关 key：

```bash
curl -H 'Authorization: Bearer gw-test' \
     http://127.0.0.1:8081/healthz

# 验证网关是否把客户端 key 替换成了 provider key
curl -H 'Authorization: Bearer gw-test' \
     http://127.0.0.1:8081/auth

# 验证 body 转发
curl -X POST \
     -H 'Authorization: Bearer gw-test' \
     -H 'Content-Type: text/plain' \
     --data 'hello' \
     http://127.0.0.1:8081/echo
```

`http_server_test` 提供 `/healthz`、`/auth` 和 `/echo` 三个测试路由。网关本身没有单独的 health 路由，请求会先鉴权，再转发到上游。

指定工作线程数：

```bash
./proxy/build/http_proxy_test --threads 4 8081 8080
```

`--threads 0` 表示只使用主 Eventloop。

## 配置

配置只从环境变量读取：

| 环境变量 | 必填 | 说明 |
| --- | --- | --- |
| `GATEWAY_API_KEY` | 是 | 客户端访问网关使用的 Bearer key |
| `DEEPSEEK_API_KEY` | 是 | 网关访问上游时替换进去的 provider key |
| `GATEWAY_TENANT` | 否 | 租户名，默认 `default` |
| `GATEWAY_METRICS_FILE` | 否 | 写入每秒 metrics 的 CSV 文件 |
| `GATEWAY_TRACE_BACKPRESSURE` | 否 | 设为 `1` 时输出背压暂停/恢复日志 |

鉴权流程：

```text
Authorization: Bearer <GATEWAY_API_KEY>
  -> 校验通过
  -> 删除客户端 Authorization
  -> 写入 Authorization: Bearer <DEEPSEEK_API_KEY>
  -> 转发上游
```

## HTTPS 上游

C++ 网关不直接做 TLS，使用 stunnel 作为本地 sidecar：

```bash
stunnel4 example/stunnel-deepseek.conf
```

然后让网关连接 stunnel 的本地端口：

```bash
GATEWAY_API_KEY=gw-test \
DEEPSEEK_API_KEY=<real-provider-key> \
./proxy/build/http_proxy_test 8081 443 api.deepseek.com 127.0.0.1 18443
```

参数顺序：

```text
proxy_port upstream_host_port upstream_host connect_ip connect_port
```

其中 `Host` 头里的域名/端口和实际 TCP 连接地址可以不同，这是为了:

```text
Host: api.deepseek.com:443
TCP:  127.0.0.1:18443  (stunnel)
```

## 背压与观测

下游写缓冲使用三档水位：

```text
low   = 256 KiB
high  = 512 KiB
limit = 1 MiB
```

- 积压达到 `high`：暂停读取上游；
- 积压降到 `low`：恢复读取上游；
- 追加数据会超过 `limit`：中止下游连接，并取消上游请求。

开启 metrics：

```bash
GATEWAY_METRICS_FILE=/tmp/gateway-metrics.csv \
GATEWAY_TRACE_BACKPRESSURE=1 \
GATEWAY_API_KEY=gw-test DEEPSEEK_API_KEY=provider-test \
./proxy/build/http_proxy_test 8081 8080
```

压测和背压演示见 [`bench/README.md`](bench/README.md)。

## 当前限制

- 只支持 HTTP/1.1，不支持 HTTP/2、WebSocket/Upgrade 和 CONNECT。
- 不支持 chunked 请求体；请求 body 需要完整解析后才进入 handler。
- 不支持 `Expect: 100-continue`，1xx 响应处理也不完整。
- 响应解析不支持 gzip 解压，上游请求固定使用 `Accept-Encoding: identity`。
- 上游 `HttpClient` 不做 keep-alive 连接池，每个请求新建一条 TCP 连接。
- TLS 完全依赖 stunnel，进程内没有 TLS。
- 当前主要是示例和手动测试，没有自动化测试套件。

## 相关文档

- [`core/http/README.md`](core/http/README.md)：HTTP 解析器、writer 和 picohttpparser 说明
- [`bench/README.md`](bench/README.md)：压测、资源采样和背压演示
