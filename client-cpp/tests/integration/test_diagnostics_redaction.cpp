/**
 * 依赖诊断私有脱敏实现，验证实际凭据字段、嵌套及多层 JSON 编码的日志脱敏。
 */
#include <agentluo/contracts/json.hpp>
#include <string>
#include "mod_diagnostics/redaction.hpp"
#include <iostream>
#include <vector>

int main() {
    using agentluo::Json;
    using agentluo::diagnostics_detail::redact_log_sensitive;
    std::vector<std::string> samples;
    for (const auto* key : {"token",
                            "login_token",
                            "message_token",
                            "sync_token",
                            "password",
                            "new_password",
                            "api_key",
                            "x-avatar-token",
                            "LOGIN_TOKEN"}) {
        const auto field = Json{{key, "private-secret\"tail\\end"}};
        samples.push_back(field.dump());
        samples.push_back(Json{{"nested", Json::array({field})}}.dump());
        samples.push_back("prefix " + field.dump() + " suffix");
        samples.push_back(Json{{"body", field.dump()}}.dump());
        samples.push_back(Json{{"body", Json{{"inner", field.dump()}}.dump()}}.dump());
        const auto encoded = Json(field.dump()).dump();
        samples.push_back(encoded.substr(1, encoded.size() - 2));
        samples.push_back(Json{{key, Json{{"secret", "private-secret"}}}}.dump());
        samples.push_back(Json{{key, Json::array({"private-secret"})}}.dump());
    }
    samples.push_back(R"({"\u006cogin_token":"private-secret"})");
    samples.push_back(R"({"message_token":"private-secret)");
    samples.push_back(R"({"sync_token":123456789})");
    samples.push_back(R"(Bearer private-secret {"password":"Bearer private-secret\"tail"})");
    samples.push_back(R"({"note":"open,"token":"private-secret"})");
    samples.push_back(R"({"body":"{\"token\":\"private-secret)");
    samples.push_back(R"({"body":"{\"token\":\"private-secret\"})");
    for (const auto& sample : samples) {
        const auto clean = redact_log_sensitive(sample);
        if (clean.find("private-secret") != std::string::npos || clean.find("tail") != std::string::npos ||
            clean.find("123456789") != std::string::npos || clean.find("[REDACTED]") == std::string::npos) {
            std::cerr << "脱敏回归失败，样本序号 " << (&sample - samples.data()) << '\n';
            return 1;
        }
        const auto original = Json::parse(sample, nullptr, false);
        if (!original.is_discarded() && Json::parse(clean, nullptr, false).is_discarded()) {
            std::cerr << "脱敏破坏 JSON 边界\n";
            return 1;
        }
    }
    const auto ordinary = R"({"username":"dev","not_token":"visible","nested":[1,true,null]})";
    if (redact_log_sensitive(ordinary) != ordinary) {
        std::cerr << "脱敏改变了普通字段\n";
        return 1;
    }
    for (const auto& sample : {Json{{"note", "Bearer private-secret\"after"}}.dump(),
                               Json("Bearer private-secret\"after").dump(),
                               Json{{"note", "Bearer private-secret\nnext"}}.dump()}) {
        const auto clean = redact_log_sensitive(sample);
        const auto parsed = Json::parse(clean, nullptr, false);
        if (parsed.is_discarded() || clean.find("private-secret") != std::string::npos ||
            (sample.find("next") != std::string::npos && clean.find("next") == std::string::npos)) {
            std::cerr << "Bearer 脱敏破坏 JSON 字符串\n";
            return 1;
        }
    }
    std::cout << samples.size() << " 个脱敏样本通过\n";
}
