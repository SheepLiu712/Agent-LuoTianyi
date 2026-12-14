/**
 * 依赖：显示服务、GLES 与可选 Cubism Core；功能：模型渲染与命中区域，维持 Stub 降级和释放语义。
 */
#pragma once
#include <agentluo/contracts/json.hpp>
#include <stdexcept>
#include <string>
#include <fstream>

namespace agentluo::live2d_detail {
struct InterfaceConfig {
    Json expressions{{"微笑脸", "normal"},
                     {"生气脸", "angry"},
                     {"呆呆脸", "dumb"},
                     {"害怕脸", "fear"},
                     {"难过脸", "sad"},
                     {"温柔脸", "ease"},
                     {"喜欢脸", "like"},
                     {"卖萌", "moemoe"},
                     {"唱歌", "sing"}};
    Json mouths{{"normal", -1.0},
                {"angry", -1.0},
                {"dumb", 1.0},
                {"fear", 0.732},
                {"sad", -1.0},
                {"ease", -1.0},
                {"like", 1.0},
                {"moemoe", 1.0}};
    // luo 模型的 ArtMesh 标识与接口 JSON 保持一致。
    Json meshes{{"头", Json::array({"ArtMesh106", "ArtMesh107", "ArtMesh108", "ArtMesh109", "ArtMesh110", "ArtMesh35",
                                    "ArtMesh36",  "ArtMesh37",  "ArtMesh38",  "ArtMesh39",  "ArtMesh40",  "ArtMesh41",
                                    "ArtMesh42",  "ArtMesh43",  "ArtMesh44",  "ArtMesh45",  "ArtMesh93",  "ArtMesh94",
                                    "ArtMesh95",  "ArtMesh96",  "ArtMesh82",  "ArtMesh84",  "ArtMesh57",  "ArtMesh180",
                                    "ArtMesh179", "ArtMesh178", "ArtMesh177", "ArtMesh176", "ArtMesh175", "ArtMesh174",
                                    "ArtMesh173", "ArtMesh172", "ArtMesh171", "ArtMesh170", "ArtMesh169", "ArtMesh168",
                                    "ArtMesh167", "ArtMesh166", "ArtMesh165", "ArtMesh164", "ArtMesh163", "ArtMesh162",
                                    "ArtMesh161", "ArtMesh159"})},
                {"手", Json::array({"ArtMesh117", "ArtMesh116", "ArtMesh115", "ArtMesh114", "ArtMesh113", "ArtMesh124",
                                    "ArtMesh125", "ArtMesh126", "ArtMesh127", "ArtMesh128", "ArtMesh131", "ArtMesh132",
                                    "ArtMesh133", "ArtMesh134", "ArtMesh135", "ArtMesh136", "ArtMesh137", "ArtMesh138",
                                    "ArtMesh140", "ArtMesh141", "ArtMesh142", "ArtMesh143", "ArtMesh144", "ArtMesh145",
                                    "ArtMesh146", "ArtMesh147"})},
                {"身体",
                 Json::array({"ArtMesh88",
                              "ArtMesh89",
                              "ArtMesh90",
                              "ArtMesh91",
                              "ArtMesh77",
                              "ArtMesh78",
                              "ArtMesh79",
                              "ArtMesh80",
                              "ArtMesh81",
                              "ArtMesh83"})}};
    Json motions{{"头", "Tap头"}, {"手", "Tap袖"}, {"身体", "Tap8"}};
    // Each state can specify an expression, a motion, both or neither.
    Json agent_reactions{
        {"idle", {{"expression", "normal"}, {"motion", "Idle"}}},
        {"listening", {{"expression", "ease"}, {"motion", "Listen"}}},
        {"thinking", {{"expression", "dumb"}, {"motion", "Think"}}},
        {"speaking", {{"expression", "normal"}, {"motion", "Speak"}}},
        {"error", {{"expression", "sad"}, {"motion", "Error"}}}};
    Json call_reactions{
        {"ringing", {{"expression", "like"}, {"motion", "Ringing"}}},
        {"active", {{"expression", "ease"}, {"motion", "Call"}}},
        {"ended", {{"expression", "normal"}, {"motion", "Idle"}}}};
    explicit InterfaceConfig(const Json& config) {
        const auto path = config.value("interface_config_path", std::string{});
        if (path.empty())
            return;
        std::ifstream input(path);
        if (!input)
            throw std::runtime_error("cannot open live2d interface config: " + path);
        Json data;
        input >> data;
        if (!data.is_object())
            throw std::invalid_argument("live2d interface config must be an object");
        auto merge = [&](const char* key, Json& target) {
            if (data.contains(key)) {
                if (!data.at(key).is_object())
                    throw std::invalid_argument(std::string(key) + " must be an object");
                target.update(data.at(key));
            }
        };
        merge("expression_projection", expressions);
        merge("mouth_value_projection", mouths);
        merge("touch_meshes", meshes);
        merge("touch_motions", motions);
        merge("agent_states", agent_reactions);
        merge("call_states", call_reactions);
        for (const auto* reactions : {&agent_reactions, &call_reactions}) {
            for (const auto& reaction : *reactions) {
                if (!reaction.is_object())
                    throw std::invalid_argument("state reaction must be an object");
                for (const auto& [field, value] : reaction.items())
                    if ((field != "expression" && field != "motion") || !value.is_string())
                        throw std::invalid_argument("state reaction accepts only expression and motion strings");
            }
        }
        for (const auto& value : expressions)
            if (!value.is_string())
                throw std::invalid_argument("expression IDs must be strings");
        for (const auto& value : mouths)
            if (!value.is_number())
                throw std::invalid_argument("mouth values must be numbers");
        for (const auto& value : motions)
            if (!value.is_string())
                throw std::invalid_argument("touch motions must be strings");
        // A single drawable ID or an array of IDs. An empty array disables the area.
        for (auto& value : meshes) {
            if (value.is_string())
                value = Json::array({value});
            if (!value.is_array())
                throw std::invalid_argument("touch meshes must be drawable IDs or arrays of IDs");
            for (const auto& id : value)
                if (!id.is_string() || id.get_ref<const std::string&>().empty())
                    throw std::invalid_argument("drawable IDs must be nonempty strings");
        }
    }
};
} // 命名空间 agentluo::live2d_detail
