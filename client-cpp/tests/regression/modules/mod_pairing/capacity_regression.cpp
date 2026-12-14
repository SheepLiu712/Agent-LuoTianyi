/**
 * 依赖实际 HTTP 解析器，覆盖手机配对续期契约、字节边界与结构限额。
 */
#include <stdexcept>
#include <string>
#include "http.hpp"
#include <gtest/gtest.h>

namespace {
using namespace agentluo::pairing_detail;
TEST(PairingCapacity, RenewalContractAndBrowserHeadersFitReducedLimits) {
    const auto body = std::string("{\"code\":\"123456\",\"token\":\"") + std::string(64, 'a') + "\"}";
    const auto wire = "POST /pair HTTP/1.1\r\nHost: 192.168.1.10:8721\r\nContent-Type: application/json\r\n"
                      "Origin: http://192.168.1.10:8721\r\nUser-Agent: " +
                      std::string(2000, 'b') + "\r\nContent-Length: " + std::to_string(body.size()) + "\r\n\r\n" + body;
    HttpRequest request;
    EXPECT_TRUE(parse_http(wire, request));
    EXPECT_EQ(request.body_, body);
    HttpRequest partial;
    EXPECT_FALSE(parse_http(wire.substr(0, wire.size() - 1), partial));
}

TEST(PairingCapacity, RejectsOversizedBodyAtHeadersBeforePayloadArrives) {
    HttpRequest request;
    const auto wire =
        "POST /pair HTTP/1.1\r\nHost: 127.0.0.1:8721\r\nContent-Length: " + std::to_string(kMaxBodyBytes + 1) +
        "\r\n\r\n";
    EXPECT_THROW(parse_http(wire, request), std::length_error);
    EXPECT_THROW(parse_http("GET /pair HTTP/1.1\r\nX-Pad: " + std::string(kMaxHeaderBytes, 'a') + "\r\n\r\n", request),
                 std::length_error);
}
} // 匿名命名空间
