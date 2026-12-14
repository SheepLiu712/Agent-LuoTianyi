/**
 * 依赖真实 IPC 客户端组件，回归超长 ID、累计 pending、过期 future 和有界错误输出。
 */
#include <agentluo/contracts/system.hpp>
#include <agentluo/contracts/json.hpp>
#include <agentluo/kernel/module_manager.hpp>
#include <cstddef>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include "client.hpp"
#include <gtest/gtest.h>
#include <sstream>
#include <unistd.h>

namespace {
using namespace agentluo;
using namespace std::chrono_literals;
using namespace agentluo::local_ipc_detail;
class ControlProbe final : public IKernelControlService {
  public:
    KernelControlResult reply{KernelControlCode::Ok, "completed", {}};
    KernelModuleRequest request;
    ResourceIdentity caller;
    std::string old_id;
    bool pending{};
    std::promise<KernelControlResult> completion;
    std::future<KernelControlResult> respond() {
        caller = current_resource_identity();
        if (pending)
            return completion.get_future();
        std::promise<KernelControlResult> done;
        done.set_value(reply);
        return done.get_future();
    }
    std::future<KernelControlResult> list(KernelControlOptions options) override {
        request.options = options;
        return respond();
    }
    std::future<KernelControlResult> load(KernelModuleRequest value) override {
        request = std::move(value);
        return respond();
    }
    std::future<KernelControlResult> unload(std::string id, KernelControlOptions options) override {
        request = {std::move(id), {}, {}, options};
        return respond();
    }
    std::future<KernelControlResult> reload(KernelModuleRequest value) override {
        return load(std::move(value));
    }
    std::future<KernelControlResult> swap_provider(std::string old, KernelModuleRequest value) override {
        old_id = std::move(old);
        return load(std::move(value));
    }
    std::future<KernelControlResult> unload_ui(KernelControlOptions) override { return respond(); }
    void submit_observed(KernelControlAction, KernelModuleRequest,
                         std::shared_ptr<IKernelControlObserver>, std::string) override {
        ADD_FAILURE() << "IPC must use the future API";
    }
};

class LocalIpcControl : public testing::Test {
  protected:
    EventBus events;
    ServiceRegistry services;
    ModuleManager manager{events, services, "."};
    ModuleContext context{events, services, agentluo::ModuleConfig{}, manager.owner_dispatcher(), RuntimePaths{}};
    std::shared_ptr<std::atomic<bool>> alive = std::make_shared<std::atomic<bool>>(true);
    RpcDispatcher dispatcher{context, alive};
    std::shared_ptr<ControlProbe> control = std::make_shared<ControlProbe>();
    void SetUp() override { services.register_service<IKernelControlService>(control); }
    Json rpc(const std::string& method, Json params = Json::object()) {
        Client client{-1, {}, {}, {}};
        line(client, Json{{"id", 7}, {"method", method}, {"params", params}}.dump(),
             dispatcher, std::make_shared<PendingBytes>());
        complete_client_requests(client);
        return Json::parse(client.output_);
    }
};

TEST_F(LocalIpcControl, MapsEveryControlFailureToExistingProtocolCodes) {
    using Code = KernelControlCode;
    const std::vector<std::pair<Code, std::string>> cases = {
        {Code::Denied, "MODULE_OPERATION_FAILED"}, {Code::InvalidRequest, "INVALID_PARAMS"},
        {Code::InvalidPath, "MODULE_OPERATION_FAILED"}, {Code::LimitExceeded, "CAPACITY_EXCEEDED"},
        {Code::QueueFull, "REQUEST_FAILED"}, {Code::Expired, "REQUEST_TIMEOUT"},
        {Code::Cancelled, "IPC_STOPPED"}, {Code::Stopped, "IPC_STOPPED"},
        {Code::NotLoaded, "MODULE_OPERATION_FAILED"}, {Code::DependencyRequired, "MODULE_OPERATION_FAILED"},
        {Code::OperationFailed, "MODULE_OPERATION_FAILED"}};
    for (const auto& [code, expected] : cases) {
        control->reply = {code, "fixed kernel detail", {}};
        const auto response = rpc("module.unload", {{"id", "sample"}});
        EXPECT_FALSE(response.at("ok").get<bool>());
        EXPECT_EQ(response.at("error").at("code"), expected);
    }
    control->reply.code = Code::QueueFull;
    const auto full = rpc("module.list");
    EXPECT_EQ(full["error"]["code"], "REQUEST_FAILED");
    EXPECT_EQ(full["error"]["message"], "IPC request failed");
    control->reply.code = Code::Denied;
    EXPECT_EQ(rpc("module.unload", {{"id", "local_ipc"}})["error"]["code"], "SELF_UNLOAD_FORBIDDEN");
    EXPECT_EQ(rpc("module.reload", {{"id", "local_ipc"}})["error"]["code"], "SELF_RELOAD_FORBIDDEN");
    EXPECT_EQ(rpc("module.swap", {{"old_id", "sample"}, {"new_id", "local_ipc"}})["error"]["code"],
              "SELF_SWAP_FORBIDDEN");
}

TEST_F(LocalIpcControl, PreservesFieldsConfigPrivacyAndModuleBudgets) {
    ResourceScope scope({"local_ipc", {}});
    const auto loaded = rpc("module.load", {{"id", "sample"}, {"path", "sample.so"},
                                           {"config", {{"token", "never-echo"}}}});
    EXPECT_EQ(loaded.at("result"), Json({{"id", "sample"}}));
    EXPECT_EQ(control->caller.owner, "local_ipc");
    EXPECT_EQ(control->request.path, "sample.so");
    ASSERT_TRUE(control->request.config);
    EXPECT_EQ(control->request.config->at("token"), "never-echo");
    EXPECT_EQ(control->request.options.timeout, kRpcResultLifetime);
    EXPECT_EQ(control->request.options.request_alive, alive);
    EXPECT_EQ(loaded.dump().find("never-echo"), std::string::npos);
    KernelModuleMetadata module;
    module.id = "sample";
    module.state = "degraded";
    module.path = "sample.so";
    module.requires_mods = {"required"};
    module.optional_mods = {"optional"};
    module.provides = {{"test.service.v1", 2}};
    module.degraded = {"optional"};
    module.status_detail = "dependencies unavailable";
    control->reply.modules = {module};
    auto rows = rpc("module.list").at("result").at("modules");
    EXPECT_EQ(rows.at(0), Json({{"id", "sample"}, {"state", "degraded"}, {"path", "sample.so"},
        {"requires", module.requires_mods}, {"optional", module.optional_mods},
        {"provides", Json::array({{{"service_id", "test.service.v1"}, {"interface_version", 2}}})},
        {"degraded_dependencies", module.degraded}, {"status_detail", module.status_detail}}));
    control->reply.modules.resize(129, module);
    EXPECT_EQ(rpc("module.list")["error"]["code"], "RESPONSE_TOO_LARGE");
    control->reply = {KernelControlCode::LimitExceeded, "control resource limit exceeded", {}};
    EXPECT_EQ(rpc("module.list")["error"]["code"], "RESPONSE_TOO_LARGE");
    control->reply.code = KernelControlCode::Ok;
    control->reply.modules = {module};
    control->reply.modules.front().path.assign(kMaxRpcResultBytes, 'x');
    EXPECT_EQ(rpc("module.list")["error"]["code"], "RESPONSE_TOO_LARGE");
    EXPECT_EQ(rpc("module.load", {{"id", 1}})["error"]["code"], "INVALID_PARAMS");
    EXPECT_EQ(rpc("module.load", {{"id", "sample"}, {"config", "bad"}})["error"]["code"], "INVALID_PARAMS");
}

TEST_F(LocalIpcControl, MissingControlLeavesBusinessRpcAvailable) {
    services.unregister_service<IKernelControlService>();
    for (const auto* method : {"module.list", "module.load", "module.unload", "module.reload", "module.swap"}) {
        const auto response = rpc(method, {{"id", "sample"}, {"old_id", "sample"}, {"new_id", "other"}});
        EXPECT_EQ(response["error"]["code"], "MODULE_OPERATION_FAILED");
        EXPECT_EQ(response["error"]["message"], "kernel control unavailable");
    }
    EXPECT_TRUE(rpc("sensor.event", {{"kind", "touch"}, {"payload", Json::object()}}).at("ok").get<bool>());
    EXPECT_EQ(rpc("call.start", {{"character_id", "test"}})["error"]["code"], "MODULE_NOT_LOADED");
}

TEST_F(LocalIpcControl, StopAndExpiryReleaseProviderFutureAndBudgetWithoutWaiting) {
    control->pending = true;
    auto process = std::make_shared<PendingBytes>();
    auto connection = std::make_shared<PendingBytes>();
    auto lease = std::make_shared<PendingLease>(process, connection, 1024);
    auto pending = dispatcher.dispatch({{"id", 1}, {"method", "module.list"}}, lease);
    auto provider = control;
    std::weak_ptr<ControlProbe> retained = control;
    services.unregister_service<IKernelControlService>();
    control.reset();
    lease.reset();
    EXPECT_EQ(process->used_.load(), 1024u);
    EXPECT_FALSE(pending());
    *alive = false;
    try {
        pending();
        FAIL() << "stopped control request succeeded";
    } catch (const RpcError& error) {
        EXPECT_EQ(error.code_, "IPC_STOPPED");
    }
    provider->completion.set_value({KernelControlCode::Cancelled, "cancelled", {}});
    provider.reset();
    EXPECT_FALSE(retained.expired());
    Client client{-1, {}, {}, {}};
    client.pending_.push_back({1, {}, std::move(pending), std::chrono::steady_clock::now() - 1ms});
    complete_client_requests(client);
    EXPECT_EQ(Json::parse(client.output_)["error"]["code"], "REQUEST_TIMEOUT");
    EXPECT_EQ(process->used_.load(), 0u);
    EXPECT_TRUE(retained.expired());
}

TEST(LocalIpcCapacity, RejectsLargeAndStructuredIdsBeforeRetainingThem) {
    EXPECT_TRUE(valid_rpc_id(Json(std::string(kMaxRpcIdBytes, 'i'))));
    EXPECT_FALSE(valid_rpc_id(Json(std::string(kMaxRpcIdBytes + 1, 'i'))));
    EXPECT_FALSE(valid_rpc_id(Json::array({1, 2})));
    EXPECT_FALSE(valid_rpc_id(Json{{"nested", "id"}}));
    EXPECT_TRUE(valid_rpc_id(Json(42)));
}

TEST(LocalIpcCapacity, ConnectionAndProcessLeasesIncludeAbandonedOwnerTasks) {
    auto process = std::make_shared<PendingBytes>();
    auto connection = std::make_shared<PendingBytes>();
    auto lease = std::make_shared<PendingLease>(process, connection, kConnectionPendingBytes);
    EXPECT_THROW(PendingLease(process, connection, 1), std::length_error);
    auto owner_retained = lease;
    lease.reset();
    EXPECT_EQ(process->used_.load(), kConnectionPendingBytes);
    owner_retained.reset();
    EXPECT_EQ(process->used_.load(), 0);
    std::vector<std::shared_ptr<PendingLease>> leases;
    constexpr std::size_t chunk_bytes = 64 * 1024;
    for (std::size_t bytes = 0; bytes < kProcessPendingBytes; bytes += chunk_bytes)
        leases.push_back(std::make_shared<PendingLease>(process, std::make_shared<PendingBytes>(), chunk_bytes));
    EXPECT_THROW(PendingLease(process, std::make_shared<PendingBytes>(), 1), std::length_error);
    leases.clear();
    EXPECT_EQ(process->used_.load(), 0);
}

TEST(LocalIpcCapacity, FourSmallPipelineRequestsFitConnectionByteBudget) {
    EventBus events;
    ServiceRegistry services;
    ModuleManager manager(events, services, ".");
    ModuleContext context(events, services, agentluo::ModuleConfig{}, manager.owner_dispatcher(), RuntimePaths{});
    RpcDispatcher dispatcher(context, std::make_shared<std::atomic<bool>>(true));
    std::size_t delivered = 0;
    auto subscription = events.subscribe<SensorEvent>([&](const auto&) {
        ++delivered;
    });
    auto process = std::make_shared<PendingBytes>();
    Client client{-1, {}, {}, {}};
    for (std::size_t index = 0; index < kMaxPendingRequests; ++index) {
        client.input_ += Json{{"id", index},
                              {"method", "sensor.event"},
                              {"params", {{"kind", "touch"}, {"payload", Json::object()}}}}
                             .dump() +
                         '\n';
    }
    queue_client_requests(client, dispatcher, process);
    complete_client_requests(client);
    EXPECT_EQ(delivered, kMaxPendingRequests);
    std::istringstream responses(client.output_);
    std::string wire;
    std::size_t responses_read = 0;
    while (std::getline(responses, wire)) {
        const auto response = Json::parse(wire);
        EXPECT_TRUE(response.at("ok").get<bool>());
        EXPECT_EQ(response.at("id").get<std::size_t>(), responses_read++);
    }
    EXPECT_EQ(responses_read, kMaxPendingRequests);
    EXPECT_EQ(process->used_.load(), 0);
}

TEST(LocalIpcCapacity, OversizedResultBecomesSendableSmallError) {
    Client client{-1, {}, {}, {}};
    client.pending_.push_back({"small-id", {}, immediate(Json{{"data", std::string(kMaxRpcResultBytes + 1, 'x')}})});
    complete_client_requests(client);
    ASSERT_TRUE(client.pending_.empty());
    ASSERT_LT(client.output_.size(), 1024);
    const auto response = Json::parse(client.output_);
    EXPECT_FALSE(response.at("ok").get<bool>());
    EXPECT_EQ(response.at("error").at("code").get<std::string>(), "RESPONSE_TOO_LARGE");
    EXPECT_EQ(response.at("id").get<std::string>(), "small-id");
}

TEST(LocalIpcCapacity, BackpressureStillReleasesExpiredFutureAndService) {
    Client client{-1, {}, std::string(kMaxOutputBytes - 1, 'x'), {}};
    std::promise<Json> promise;
    auto service = std::make_shared<int>(1);
    std::weak_ptr<int> service_lifetime = service;
    auto pending = await(promise.get_future(), service, [](Json value) {
        return value;
    });
    service.reset();
    client.pending_.push_back({1, {}, std::move(pending), std::chrono::steady_clock::now() - 1ms});
    complete_client_requests(client);
    EXPECT_TRUE(service_lifetime.expired());
    EXPECT_EQ(client.pending_.size(), 1);
    client.output_.clear();
    complete_client_requests(client);
    EXPECT_TRUE(client.pending_.empty());
    EXPECT_EQ(Json::parse(client.output_).at("error").at("code").get<std::string>(), "REQUEST_TIMEOUT");
}

TEST(LocalIpcCapacity, FullInputWithoutNewlineProducesErrorWithoutAnotherRead) {
    int sockets[2];
    ASSERT_EQ(::socketpair(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0, sockets), 0);
    Client client{sockets[0], std::string(kMaxInputBytes - 1, 'x'), {}, {}};
    ASSERT_EQ(::send(sockets[1], "x", 1, MSG_NOSIGNAL), 1);
    EXPECT_TRUE(receive_client(client));
    EXPECT_TRUE(client.closing_);
    EXPECT_TRUE(client.input_.empty());
    complete_client_requests(client);
    EXPECT_EQ(Json::parse(client.output_).at("error").at("code").get<std::string>(), "CAPACITY_EXCEEDED");
    ::close(sockets[0]);
    ::close(sockets[1]);
}

TEST(LocalIpcCapacity, JsonDepthAndNodeLimitsRejectBeforeDispatch) {
    EXPECT_THROW(parse_rpc(std::string(40, '[') + "0" + std::string(40, ']')), std::length_error);
    std::string nodes = "[0";
    for (std::size_t index = 0; index < kMaxRpcNodes; ++index)
        nodes += ",0";
    nodes += ']';
    EXPECT_THROW(parse_rpc(nodes), std::length_error);
}
} // 匿名命名空间
