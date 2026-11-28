#pragma once

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <functional>
#include <mutex>
#include <ostream>
#include <pthread.h>
#include <string>
#include <thread>

namespace proxy
{

class GatewayMetrics
{
public:
    explicit GatewayMetrics(bool trace_backpressure) : _trace_backpressure(trace_backpressure) {}

    std::atomic<uint64_t> requests{0};
    std::atomic<uint64_t> auth_rejected{0};
    std::atomic<uint64_t> proxy_completed{0};

    static long long TimestampMs()
    {
        using namespace std::chrono;
        return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
    }

    void ObservePending(uint64_t pending)
    {
        auto peak = _peak_pending.load(std::memory_order_relaxed);
        while (peak < pending &&
               !_peak_pending.compare_exchange_weak(peak, pending, std::memory_order_relaxed)) {}
    }

    void Backpressure(bool paused, int connection_id, uint64_t pending)
    {
        auto &counter = paused ? _pauses : _resumes;
        counter.fetch_add(1, std::memory_order_relaxed);
        ObservePending(pending);
        if (_trace_backpressure)
        {
            std::printf("ts_ms=%lld level=INFO event=%s conn_id=%d pending_bytes=%llu\n",
                        TimestampMs(), paused ? "backpressure_pause" : "backpressure_resume",
                        connection_id, static_cast<unsigned long long>(pending));
        }
    }

    void UpstreamError(int connection_id, bool after_headers, const std::string &reason)
    {
        if (after_headers) _errors_after_headers.fetch_add(1, std::memory_order_relaxed);
        if (_upstream_errors.IncrementAndShouldLog())
        {
            std::printf("ts_ms=%lld level=WARN event=upstream_error conn_id=%d after_headers=%d reason=\"%s\"\n",
                        TimestampMs(), connection_id, static_cast<int>(after_headers), reason.c_str());
        }
    }

    void DownstreamCancelled(int connection_id)
    {
        if (_cancelled.IncrementAndShouldLog())
            std::printf("ts_ms=%lld level=INFO event=downstream_cancelled conn_id=%d\n", TimestampMs(), connection_id);
    }

    void OutputLimit(int connection_id, uint64_t pending)
    {
        ObservePending(pending);
        if (_output_limit.IncrementAndShouldLog())
        {
            std::printf("ts_ms=%lld level=WARN event=output_limit conn_id=%d pending_bytes=%llu\n",
                        TimestampMs(), connection_id, static_cast<unsigned long long>(pending));
        }
    }

    static void WriteHeader(std::ostream &out)
    {
        out << "ts_ms,requests,auth_rejected,proxy_completed,active_sessions,upstream_errors,"
               "upstream_errors_after_headers,downstream_cancelled,output_limit,backpressure_pauses,"
               "backpressure_resumes,peak_pending_bytes\n";
    }

    void WriteSample(std::ostream &out, size_t active_sessions) const
    {
        out << TimestampMs() << ','
            << requests.load(std::memory_order_relaxed) << ','
            << auth_rejected.load(std::memory_order_relaxed) << ','
            << proxy_completed.load(std::memory_order_relaxed) << ',' << active_sessions << ','
            << _upstream_errors.total.load(std::memory_order_relaxed) << ','
            << _errors_after_headers.load(std::memory_order_relaxed) << ','
            << _cancelled.total.load(std::memory_order_relaxed) << ','
            << _output_limit.total.load(std::memory_order_relaxed) << ','
            << _pauses.load(std::memory_order_relaxed) << ','
            << _resumes.load(std::memory_order_relaxed) << ','
            << _peak_pending.load(std::memory_order_relaxed) << '\n' << std::flush;
    }

private:
    struct EventCounter
    {
        std::atomic<uint64_t> total{0};

        bool IncrementAndShouldLog()
        {
            total.fetch_add(1, std::memory_order_relaxed);
            using namespace std::chrono;
            const auto now = duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
            auto next = next_log_ms.load(std::memory_order_relaxed);
            return now >= next && next_log_ms.compare_exchange_strong(next, now + 1000, std::memory_order_relaxed);
        }

    private:
        std::atomic<int64_t> next_log_ms{0};
    };

    bool _trace_backpressure;
    EventCounter _upstream_errors;
    EventCounter _cancelled;
    EventCounter _output_limit;
    std::atomic<uint64_t> _errors_after_headers{0};
    std::atomic<uint64_t> _pauses{0};
    std::atomic<uint64_t> _resumes{0};
    std::atomic<uint64_t> _peak_pending{0};
};

// Enabled only when a metrics file is configured. Sampling stays off the I/O loops.
class MetricsSampler
{
public:
    MetricsSampler(std::ostream &out, const GatewayMetrics &metrics, std::function<size_t()> active_sessions)
        : _thread([this, &out, &metrics, active_sessions] {
            pthread_setname_np(pthread_self(), "gw-metrics");
            GatewayMetrics::WriteHeader(out);
            for (;;)
            {
                metrics.WriteSample(out, active_sessions());
                if (!out)
                {
                    std::fprintf(stderr, "Failed to write gateway metrics\n");
                    return;
                }
                std::unique_lock<std::mutex> lock(_mutex);
                if (_wake.wait_for(lock, std::chrono::seconds(1), [this] { return _stop; })) return;
            }
        }) {}

    ~MetricsSampler()
    {
        {
            std::lock_guard<std::mutex> lock(_mutex);
            _stop = true;
        }
        _wake.notify_one();
        _thread.join();
    }

private:
    std::mutex _mutex;
    std::condition_variable _wake;
    bool _stop = false;
    std::thread _thread;
};

} // namespace proxy
