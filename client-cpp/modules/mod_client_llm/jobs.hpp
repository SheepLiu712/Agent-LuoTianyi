#pragma once

#include <atomic>
#include <cstdint>
#include <list>
#include <memory>
#include <string>
#include <thread>

namespace agentluo::client_llm_detail {
struct Session {
    std::uint64_t transport{}, authentication{};
    std::string account;
    bool operator==(const Session&) const = default;
};

struct Job {
    std::atomic<bool> cancelled_{};
    std::atomic<bool> finished_{};
    Session session_;
    std::string request_id_;
    std::thread worker_;
};

using Jobs = std::list<std::shared_ptr<Job>>;

inline void cancel_jobs(Jobs& jobs) {
    for (auto& job : jobs)
        job->cancelled_ = true;
}

inline void join_jobs(Jobs& jobs) {
    for (auto& job : jobs)
        job->worker_.join();
}

inline Jobs take_finished_jobs(Jobs& jobs) {
    Jobs finished;
    for (auto it = jobs.begin(); it != jobs.end();) {
        auto current = it++;
        if ((*current)->finished_)
            finished.splice(finished.end(), jobs, current);
    }
    return finished;
}
} // namespace agentluo::client_llm_detail
