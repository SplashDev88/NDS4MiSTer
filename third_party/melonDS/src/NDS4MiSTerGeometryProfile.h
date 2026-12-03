// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <array>
#include <chrono>
#include <cstdint>

namespace melonDS {
// Owned by the single geometry-command thread. Diagnostic host state only;
// never serialized as guest state or shared with raster workers.
enum class GeometryStage : unsigned { Matrix, Vertex, Lighting, Clipping, Polygon, Count };
struct GeometryStageTotals {
    static constexpr unsigned Count=unsigned(GeometryStage::Count);
    std::array<std::uint64_t,Count> exclusive_ns{}, calls{};
};
class GeometryProfile {
public:
    using Clock=std::uint64_t(*)();
    bool enabled=false;
    GeometryStageTotals totals{};
    explicit GeometryProfile(Clock clock=now) noexcept : clock_(clock) {}
    GeometryProfile(const GeometryProfile&)=delete;
    GeometryProfile& operator=(const GeometryProfile&)=delete;
    class Scope {
    public:
        Scope(GeometryProfile& profile,GeometryStage stage,bool selected=true) noexcept
            : profile_(profile.enabled && selected ? &profile : nullptr),stage_(unsigned(stage)) {
            if(!profile_) return;
            parent_=profile_->active_;
            begin_=profile_->clock_();
            profile_->active_=this;
        }
        ~Scope() {
            if(!profile_) return;
            const auto elapsed=profile_->clock_()-begin_;
            profile_->totals.exclusive_ns[stage_]+=elapsed-children_;
            ++profile_->totals.calls[stage_];
            if(parent_) parent_->children_+=elapsed;
            profile_->active_=parent_;
        }
        Scope(const Scope&)=delete;
        Scope& operator=(const Scope&)=delete;
    private:
        GeometryProfile* profile_;
        unsigned stage_;
        Scope* parent_=nullptr;
        std::uint64_t begin_=0,children_=0;
    };
private:
    static std::uint64_t now() noexcept {
        return std::chrono::duration_cast<std::chrono::nanoseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count();
    }
    Clock clock_;
    Scope* active_=nullptr;
};
} // namespace melonDS
