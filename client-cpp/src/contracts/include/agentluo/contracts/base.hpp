#pragma once
#include <agentluo/contracts/json.hpp>
#include <stdexcept>
#include <string>
#include <utility>

namespace agentluo {
class ProtocolError : public std::runtime_error {
  public:
    long status;
    Json body;
    std::string code, agreement_version;
    ProtocolError(long s, Json b) : std::runtime_error(b.dump()), status(s), body(std::move(b)) {
        auto detail = body.value("detail", Json{});
        code = body.value("code", detail.is_object() ? detail.value("code", std::string{}) : std::string{});
        agreement_version = body.value(
            "agreement_version", detail.is_object() ? detail.value("agreement_version", std::string{}) : std::string{});
    }
};
}
