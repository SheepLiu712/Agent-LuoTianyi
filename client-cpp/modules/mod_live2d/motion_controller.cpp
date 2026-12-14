#include "motion_controller.hpp"
#if AGENTLUO_HAS_CUBISM
#include "render_support.hpp"
namespace agentluo::live2d_detail {
namespace {
// motion3 原生段支持线性、三次贝塞尔（含非受限时间）、阶跃和反向阶跃。
float curve_value(const Json& segments, double elapsed_seconds) {
    if (!segments.is_array() || segments.size() < 2)
        throw std::runtime_error("invalid motion curve");
    float x = segments.at(0).get<float>(), y = segments.at(1).get<float>();
    for (std::size_t i = 2; i < segments.size();) {
        const int type = segments.at(i++).get<int>();
        if (type == 1) {
            float x1 = segments.at(i++).get<float>(), y1 = segments.at(i++).get<float>();
            float x2 = segments.at(i++).get<float>(), y2 = segments.at(i++).get<float>();
            float x3 = segments.at(i++).get<float>(), y3 = segments.at(i++).get<float>();
            if (elapsed_seconds <= x3) {
                auto bezier = [](float first, float second, float curve, float fourth, float fraction) {
                    float remaining_fraction = 1 - fraction;
                    return remaining_fraction * remaining_fraction * remaining_fraction * first +
                           3 * remaining_fraction * remaining_fraction * fraction * second +
                           3 * remaining_fraction * fraction * fraction * curve +
                           fraction * fraction * fraction * fourth;
                };
                float lower = 0, upper = 1;
                for (int count = 0; count < 24; ++count) {
                    float midpoint = (lower + upper) * .5f;
                    if (bezier(x, x1, x2, x3, midpoint) < elapsed_seconds)
                        lower = midpoint;
                    else
                        upper = midpoint;
                }
                return bezier(y, y1, y2, y3, (lower + upper) * .5f);
            }
            x = x3;
            y = y3;
        } else {
            if (type < 0 || type > 3)
                throw std::runtime_error("unsupported motion segment");
            float next_x = segments.at(i++).get<float>(), next_y = segments.at(i++).get<float>();
            if (elapsed_seconds <= next_x) {
                if (type == 2)
                    return elapsed_seconds < next_x ? y : next_y;
                if (type == 3)
                    return elapsed_seconds <= x ? y : next_y;
                return next_x == x
                           ? next_y
                           : y + (next_y - y) *
                                     std::clamp(static_cast<float>((elapsed_seconds - x) / (next_x - x)), 0.f, 1.f);
            }
            x = next_x;
            y = next_y;
        }
    }
    return y;
}
}
void MotionController::parameter(const std::string& id, float value, const std::string& mode) {
    const auto iterator = parameters_.find(id);
    if (iterator == parameters_.end())
        return;
    const int i = iterator->second;
    float& target = csmGetParameterValues(model_)[i];
    if (mode == "Add")
        target += value;
    else if (mode == "Multiply")
        target *= value;
    else
        target = value;
    target = std::clamp(target, csmGetParameterMinimumValues(model_)[i], csmGetParameterMaximumValues(model_)[i]);
}

void MotionController::initialize(csmModel* model,
                                  AssetBudget& asset_budget,
                                  const std::filesystem::path& base,
                                  const Json& references) {
    model_ = model;
    const int count = csmGetParameterCount(model_);
    const auto* ids = csmGetParameterIds(model_);
    if (count < 0 || csmGetPartCount(model_) < 0)
        throw std::runtime_error("invalid Cubism parameter/part count");
    auto defaults = asset_budget.reserve(static_cast<std::uint64_t>(count) * sizeof(float), "parameter defaults");
    defaults_.assign(csmGetParameterDefaultValues(model_), csmGetParameterDefaultValues(model_) + count);
    defaults.retain();
    for (int i = 0; i < count; ++i) {
        auto metadata = asset_budget.reserve(AssetBudget::entry_bytes(std::char_traits<char>::length(ids[i])),
                                             "parameter metadata");
        parameters_[ids[i]] = i;
        metadata.retain();
    }
    for (int i = 0; i < csmGetPartCount(model_); ++i) {
        const auto* id = csmGetPartIds(model_)[i];
        auto metadata =
            asset_budget.reserve(AssetBudget::entry_bytes(std::char_traits<char>::length(id)), "part metadata");
        parts_[id] = i;
        metadata.retain();
    }
    // CPU admission completes before any PNG decode or GPU allocation.
    if (references.contains("Expressions"))
        for (const auto& expression : references.at("Expressions")) {
            const auto& value =
                expressions_.load(base / expression.at("File").get_ref<const std::string&>(), asset_budget);
            if (value.contains("Parameters") && !value.at("Parameters").is_array())
                throw std::runtime_error("invalid Cubism expression parameters");
            expressions_.alias(expression.at("Name").get_ref<const std::string&>(), value, asset_budget);
        }
    const Json empty_groups = Json::object();
    const auto& groups = references.contains("Motions") ? references.at("Motions") : empty_groups;
    for (auto iterator = groups.begin(); iterator != groups.end(); ++iterator) {
        for (std::size_t i = 0; i < iterator.value().size(); ++i) {
            const auto& file = iterator.value().at(i).at("File").get_ref<const std::string&>();
            auto alias_scratch = asset_budget.reserve(4 * AssetBudget::entry_bytes(file.size()) +
                                                          AssetBudget::entry_bytes(iterator.key().size()),
                                                      "motion path/alias scratch");
            const auto& motion = motions_.load(base / file, asset_budget);
            if ((motion.contains("Meta") && !motion.at("Meta").is_object()) ||
                (motion.contains("Curves") && !motion.at("Curves").is_array()))
                throw std::runtime_error("invalid Cubism motion metadata/curves");
            if (motion.contains("Meta")) {
                (void)motion.at("Meta").value("Duration", 0.0);
                (void)motion.at("Meta").value("Loop", false);
            }
            if (motion.contains("Curves"))
                for (const auto& curve : motion.at("Curves"))
                    curve_value(curve.at("Segments"), 0);
            motions_.alias(iterator.key() + ":" + std::to_string(i), motion, asset_budget);
            motions_.alias(std::filesystem::path(file).stem().string(), motion, asset_budget);
            if (i == 0)
                motions_.alias(iterator.key(), motion, asset_budget);
        }
    }
}

void MotionController::update_model(const Frame& frame) {
    std::copy(defaults_.begin(), defaults_.end(), csmGetParameterValues(model_));
    if (frame.expression_revision != expression_revision_) {
        expression_ = expressions_.find(frame.state.expression_id);
        expression_revision_ = frame.expression_revision;
    }
    if (frame.motion_revision != motion_revision_) {
        motion_ = motions_.find(frame.state.last_motion);
        motion_start_seconds_ = frame.elapsed_seconds;
        motion_revision_ = frame.motion_revision;
    }
    if (motion_ && motion_->is_object()) {
        static const Json empty_meta = Json::object();
        const auto& meta = motion_->contains("Meta") ? motion_->at("Meta") : empty_meta;
        const double duration = meta.value("Duration", 0.0);
        double motion_elapsed_seconds = frame.elapsed_seconds - motion_start_seconds_;
        if (duration > 0 && meta.value("Loop", false))
            motion_elapsed_seconds = std::fmod(motion_elapsed_seconds, duration);
        if (motion_elapsed_seconds <= duration && motion_->contains("Curves"))
            for (const auto& curve : motion_->at("Curves")) {
                const auto& target = curve.at("Target").get_ref<const std::string&>();
                const auto& id = curve.at("Id").get_ref<const std::string&>();
                const float value = curve_value(curve.at("Segments"), motion_elapsed_seconds);
                if (target == "Parameter")
                    parameter(id, value);
                else if (target == "PartOpacity" && parts_.contains(id))
                    csmGetPartOpacities(model_)[parts_.at(id)] = std::clamp(value, 0.f, 1.f);
            }
    }
    if (expression_ && expression_->is_object() && expression_->contains("Parameters"))
        for (const auto& parameter_value : expression_->at("Parameters"))
            parameter(parameter_value.at("Id").get_ref<const std::string&>(),
                      parameter_value.at("Value").get<float>(),
                      parameter_value.value("Blend", std::string("Add")));
    const float blink = frame.state.auto_blink ? 1.f - blink_amount(frame.elapsed_seconds) : 1.f;
    parameter("ParamEyeLOpen", blink);
    parameter("ParamEyeROpen", blink);
    parameter("ParamBreath", .5f + .5f * std::sin(static_cast<float>(frame.elapsed_seconds) * 2));
    parameter("ParamMouthOpenY", frame.state.mouth_open);
    csmResetDrawableDynamicFlags(model_);
    csmUpdateModel(model_);
}
} // namespace agentluo::live2d_detail
#endif
