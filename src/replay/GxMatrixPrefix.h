// SPDX-License-Identifier: GPL-3.0-or-later
// Matrix/stack semantics derived from melonDS GPU3D.cpp.
// Copyright 2016-2026 melonDS team. See third_party/melonDS for its license.
// This private prefix owner never draws or accesses the renderer's state.
#pragma once

#include "types.h"
#include "NDS4MiSTerMaterialVector.h"
#include "GxBoxTest.h"
#include <algorithm>
#include <array>
#include <cstdint>
#include <vector>
#include "NDS4MiSTerBoxHistory.h"

namespace melonDS {
// Reuse the oracle's exact fixed-point arithmetic, including rounding order.
void MatrixLoadIdentity(s32*);
void MatrixLoad4x4(s32*, s32*);
void MatrixLoad4x3(s32*, s32*);
void MatrixMult4x4(s32*, s32*);
void MatrixMult4x3(s32*, s32*);
void MatrixMult3x3(s32*, s32*);
void MatrixScale(s32*, s32*);
void MatrixTranslate(s32*, s32*);
}

namespace nds4mister::replay {

class GxMatrixPrefix {
public:
    using Matrix = std::array<melonDS::s32, 16>;
    GxMatrixPrefix() { reset(); }
    void reset()
    {
        for (auto* m : {&projection_, &position_, &vector_, &texture_})
            melonDS::MatrixLoadIdentity(m->data());
        projection_stack_ = {}; texture_stack_ = {};
        position_stack_ = {}; vector_stack_ = {};
        mode_ = projection_sp_ = position_sp_ = texture_sp_ = 0;
        partial_count_ = partial_tag_ = status_ = 0;
        material_count_ = 0;
        heavy_materials_ = false;
        player_request_ = false;
        kart_tail_fits_ = false; params_ = {}; deferred_.clear(); deferred_head_ = 0; deferred_cost_ = 0;
        enabled_ = true; swapped_ = false; valid_ = true;
        polygon_attr_ = current_polygon_attr_ = 0;
        invalid_reason_ = invalid_tag_ = invalid_partial_ = 0;
        deferred_peak_ = 0;
    }
    // Intake only. Use the last completed draw as the scheduling hint,
    // independent of the title screen, level or region.
    bool heavyMaterials() const { return valid_ && enabled_ && heavy_materials_; }
    void materialVector(bool enabled) { material_vector_ = enabled; }
    // For Kart the next draw can arrive almost entirely before VBlank.
    // Keep a bounded FIFO and pay down only one command interval of
    // deferred work at a time. No fast reply until it has drained.
    // Called only by replay immediately before publishing an ordered
    // response. The external bank may retain work after the first query
    // following VBlank. LCD-only packets can intervene before intake
    // adopts this state, so never transfer a blocked or queued SWAP.
    template<class GPU>
    static unsigned kartQueueDepth(const GPU& g) {
        return g.ExternalBatchCount - g.ExternalBatchRead;
    }
    template<class GPU>
    bool seedKart(GPU& g)
    {
        if (!g.GeometryEnabled || !g.ExternalCommandReplay || g.FlushRequest ||
            g.ExecParamCount || g.CycleCount > 512 ||
            !g.CmdPIPE.IsEmpty() || !g.CmdFIFO.IsEmpty() ||
            !g.CmdStallQueue.IsEmpty() || kartQueueDepth(g)>16384u) return false;
        if (!kartQueueDepth(g) && (g.NumPushPopCommands || g.NumTestCommands ||
            (g.GXStat & 0x08004001u))) return false;
        reset();
        // No synthetic clock or immediate answer. The next real command
        // or fence supplies the usual bounded execution allowance.
        for (auto i=g.ExternalBatchRead; i<g.ExternalBatchCount; ++i) {
            const auto& cmd = g.ExternalBatch[i];
            if (cmd.Command == 0x50) { invalidate(); return false; }
            deferred_.push_back({cmd.Command,cmd.Param});
            deferred_cost_ += deferred_cost(cmd.Command);
        }
        deferred_peak_ = unsigned(deferred_.size());
        if (deferred_cost_ > MaxDeferredCost && g.NormalPipeline <= 7 &&
            g.ExternalOverflow.empty() && g.PolygonPipeline <= 35 &&
            g.VertexSlotCounter >= 0 && g.VertexSlotCounter <= 9)
            kart_tail_fits_ = boundedKartTail(g.PolygonMode, g.VertexNumInPoly);
        kart_backlog_ = true;
        mode_ = g.MatrixMode;
        status_ = g.GXStat & 0xc0008002u;
        polygon_attr_ = g.PolygonAttr;
        current_polygon_attr_ = g.CurPolygonAttr;
        position_sp_ = g.PosMatrixStackPointer & 63u;
        projection_sp_ = g.ProjMatrixStackPointer & 1u;
        texture_sp_ = g.TexMatrixStackPointer & 1u;
        std::copy_n(g.ProjMatrix, 16, projection_.begin());
        std::copy_n(g.PosMatrix, 16, position_.begin());
        std::copy_n(g.VecMatrix, 16, vector_.begin());
        std::copy_n(g.TexMatrix, 16, texture_.begin());
        std::copy_n(g.ProjMatrixStack, 16, projection_stack_.begin());
        std::copy_n(g.TexMatrixStack, 16, texture_stack_.begin());
        for (unsigned i=0; i<32; ++i) {
            std::copy_n(g.PosMatrixStack[i], 16, position_stack_[i].begin());
            std::copy_n(g.VecMatrixStack[i], 16, vector_stack_[i].begin());
        }
        return true;
    }
    void kartBacklog(bool on) { kart_backlog_ = on; }
    void reuse_box_tests(bool enabled) { reuse_boxes_ = enabled; }
    bool valid() const { return valid_; }
    unsigned invalid_reason() const { return invalid_reason_; }
    unsigned invalid_tag() const { return invalid_tag_; }
    unsigned invalid_partial() const { return invalid_partial_; }
    unsigned deferred_peak() const { return deferred_peak_; }
    void invalidate() { valid_ = false; deferred_.clear(); deferred_head_ = 0; deferred_cost_ = 0; }

    [[gnu::always_inline]] inline void command(std::uint8_t tag, std::uint32_t value)
    {
        if (!valid_ || !enabled_) return;
        if (!swapped_ && deferred_head_ == deferred_.size()) {
            // VTX_16 has two words. Its only visible effect in the matrix
            // shadow is the busy state between them. A different pending
            // command must still reach the ordered invalidation path.
            if (tag == 0x23 && (!partial_count_ || partial_tag_ == tag)) {
                partial_tag_ = tag;
                params_[partial_count_] = static_cast<melonDS::s32>(value);
                partial_count_ ^= 1u;
                return;
            }
            if (partial_count_ && partial_tag_ == tag &&
                partial_count_ + 1 < parameters(tag)) {
                params_[partial_count_++] = static_cast<melonDS::s32>(value);
                return;
            }
            if (!partial_count_) {
                switch (tag) {
                case 0x00: case 0x20: case 0x21: case 0x22:
                case 0x24: case 0x25: case 0x26: case 0x27: case 0x28:
                case 0x2a: case 0x2b: case 0x30: case 0x31: case 0x32:
                case 0x33: case 0x41: case 0x60: case 0x72:
                    return;
                }
            }
        }
        command_ordered(tag, value);
    }

    // The caller has proved all three tags lie in 0x20..0x27. Only VTX_16
    // has two words; a complete adjacent pair has no matrix or query result.
    void vertex_triplet(std::uint8_t a, std::uint8_t b, std::uint8_t c,
                        std::uint32_t x, std::uint32_t y, std::uint32_t z)
    {
        if (!valid_ || !enabled_) return;
        if (!swapped_ && !partial_count_ && deferred_head_ == deferred_.size())
        {
            const bool first = a == 0x23, middle = b == 0x23, last = c == 0x23;
            if ((!last && first == middle) || (!first && middle == last))
                return;
        }
        // Preserve partial command errors, deferred ordering and busy state.
        command(a, x);
        command(b, y);
        command(c, z);
    }

    void vblank()
    {
        if (!valid_ || !enabled_) return;
        swapped_ = false;
    }
    // VBlank releases SWAP; execution time comes from the next ordered GX
    // command/query, exactly as in the existing replay owner.
    void settle() { if (enabled_ && !swapped_) drain(); }

    // A Kart matrix fence after VBlank may be the first clock advance
    // since SWAP. Account for the queued geometry in the replay clock,
    // without waiting in real time or advancing another display line.
    // Only extend a single, released bank. A second SWAP and tests keep
    // the ordinary ordered path, as do partial and oversized requests.
    unsigned settleKartFence()
    {
        if (!valid_ || !enabled_ || !kart_backlog_ || swapped_ || partial_count_ ||
            kart_tail_fits_ || deferred_cost_ <= MaxDeferredCost ||
            deferred_cost_ > 1000000u) {
            settle();
            return 0;
        }
        for (auto i=deferred_head_; i<deferred_.size(); ++i) {
            const auto op = deferred_[i].tag;
            if (op==0x50 || op>=0x70) {
                settle();
                return 0;
            }
        }
        const unsigned extra = deferred_cost_ - MaxDeferredCost;
        kart_tail_fits_ = true;
        drain();
        return extra;
    }

    void power(std::uint32_t address, std::uint32_t value, unsigned bytes)
    {
        // Only POWCNT1's low byte controls the geometry engine. Writes to its
        // screen-swap/high byte must not spuriously enable or disable it.
        if (address == 0x04000304u && bytes != 0) {
            enabled_ = (value & 8u) != 0;
        }
    }

    void gxstat(std::uint32_t address, std::uint32_t value, unsigned bytes)
    {
        std::uint32_t word = 0, mask = 0;
        for (unsigned i = 0; i < bytes; ++i) {
            if (address + i < 0x04000600u || address + i > 0x04000603u) continue;
            const auto shift = 8u * (address + i - 0x04000600u);
            word |= ((value >> (8u * i)) & 255u) << shift;
            mask |= 255u << shift;
        }
        if (word & 0x8000u) {
            status_ &= ~0x8000u;
            projection_sp_ = texture_sp_ = 0;
        }
        if (mask & 0xc0000000u)
            status_ = (status_ & ~0xc0000000u) | (word & 0xc0000000u);
    }

    Matrix clip() const
    {
        auto result = projection_;
        auto position = position_;
        melonDS::MatrixMult4x4(result.data(), position.data());
        return result;
    }
    const Matrix& vector() const { return vector_; }
    // Exact 15-bit signed rotations and a shared page for each translation axis.
    // Form the response separately. On failure leave every normal word intact.
    template <class Stack>
    static inline bool pack_player_matrices(const Stack& stack, std::uint32_t* clip, std::uint32_t* vec)
    {
        const unsigned slots[] = {11,14,15,6};
        std::uint32_t words[25];
        std::uint32_t tag = 0x4e340000u;
        for (unsigned j=0; j<3; j++) {
            int lo = stack[11][12+j];
            for (auto i : slots) if (stack[i][12+j]<lo) lo=stack[i][12+j];
            if (lo < -8388608 || lo >= 8388608) return false;
            const std::uint32_t page = static_cast<std::uint32_t>(lo) & 0xfffc0000u;
            tag |= ((page>>18)&63u) << (6*j);
            for (unsigned i=0;i<4;i++) {
                const auto& m=stack[slots[i]];
                const auto a=static_cast<std::uint32_t>(m[4*j]);
                const auto b=static_cast<std::uint32_t>(m[4*j+1]);
                const auto c=static_cast<std::uint32_t>(m[4*j+2]);
                const auto t=static_cast<std::uint32_t>(m[12+j])-page;
                if (((a+16384u)|(b+16384u)|(c+16384u))>=32768u || t>=524288u ||
                    m[j*4+3]!=0 || m[15]!=4096) return false;
                words[i*6+2*j] = (a&32767u) | ((b&32767u)<<15) | (t<<30);
                words[i*6+2*j+1] = (c&32767u) | ((t>>2)<<15);
            }
        }
        for (unsigned i=0;i<15;++i) clip[i]=words[i];
        clip[15]=tag;
        for (unsigned i=0;i<9;++i) vec[i]=words[i+15];
        return true;
    }
    bool playerFourPending() const { return player_request_; }
    bool playerFour(std::uint32_t* clip, std::uint32_t* vec) const {
        if (!player_request_ || !enabled_ || !valid_ || mode_ != 0u ||
            (status() & 0x08000001u)) return false;
        for (unsigned i=0; i<16; ++i) {
            if (projection_[i] != (i%5==0 ? 4096 : 0) ||
                static_cast<std::uint32_t>(position_stack_[11][i]) != clip[i]) return false;
        }
        return pack_player_matrices(position_stack_, clip, vec);
    }
    // A settled SWAP freezes the visible matrices until VBlank. The
    // external command bank still raises two bits at enqueue time, even
    // though those commands cannot execute yet. Inspect only its live tail.
    bool kartFrozen() const {
        return kart_backlog_ && valid_ && enabled_ && swapped_ && !partial_count_;
    }
    std::uint32_t kartFenceStatus() const {
        auto value = status();
        if (kartFrozen()) {
            for (auto i = deferred_head_; i < deferred_.size(); ++i) {
                const auto tag = deferred_[i].tag;
                if (tag == 0x11 || tag == 0x12) value |= 0x4000u;
                if (tag >= 0x70 && tag <= 0x72) value |= 1u;
                if ((value & 0x4001u) == 0x4001u) break;
            }
        }
        return value;
    }
    std::uint32_t status() const
    {
        return status_ | 0x06000000u | ((position_sp_ & 31u) << 8) |
            ((projection_sp_ & 1u) << 13) |
            ((partial_count_ && (partial_tag_ == 0x70 || partial_tag_ == 0x71)) ? 1u : 0u) |
            ((swapped_ || deferred_head_ != deferred_.size() || partial_count_) ?
                0x08000000u : 0u);
    }

private:
    // Keep the ordered/deferred path out of the settled-command shortcut.
    // On ARM32 its stack/register setup otherwise runs even for ignored
    // single-word vertex commands. Only command() calls this after checking
    // enabled/valid state; all deferred ordering and accounting is unchanged.
    [[gnu::noinline]] void command_ordered(std::uint8_t tag, std::uint32_t value)
    {
        if (!swapped_) drain();
        if (swapped_ || deferred_head_ != deferred_.size()) {
            // Consecutive SWAPs can keep a live tail across many VBlanks.
            // Entries before head already executed and no longer consume
            // the pending-work budget. Reclaim them only at the storage cap
            // to avoid moving the live tail on every command/frame.
            const auto limit = kart_backlog_ ? 65536u : MaxDeferred;
            if (deferred_.size() == limit && deferred_head_ != 0) {
                deferred_.erase(deferred_.begin(),
                    deferred_.begin() + deferred_head_);
                deferred_head_ = 0;
            }
            // A bounded fallback to the existing replay owner is preferable
            // to guessing after an unsupported/malformed command sequence.
            if (deferred_.size() == limit) {
                invalid_reason_ = 1; invalid_tag_ = tag; invalidate(); return;
            }
            const auto cost = deferred_cost(tag);
            if (!kart_backlog_ && deferred_cost_ + cost > MaxDeferredCost) {
                invalid_reason_ = 3; invalid_tag_ = tag; invalidate(); return;
            }
            kart_tail_fits_ = false;
            deferred_.push_back({tag, value});
            deferred_cost_ += cost;
            deferred_peak_ = std::max(deferred_peak_,
                unsigned(deferred_.size() - deferred_head_));
        } else execute(tag, value);
    }

    struct Command { std::uint8_t tag; std::uint32_t value; };
    // Count execution work separately from parameter words. DS startup may
    // initialize all 32 matrix-stack entries behind SWAP, exceeding 512 words
    // without approaching one query's 32768 geometry-clock allowance.
    // Allow 16 cycles for simple state/attribute commands, 64 for a complete
    // vertex command or single-word matrix/stack command, 80 for multiword
    // matrices, 128 for other ordinary commands, and 512 for SWAP/BOX_TEST.
    // These exceed the vendored command/pipeline costs; treating every
    // texcoord as a vertex falsely rejects FFT A2's startup draw bursts.
    // Reserve 2768 cycles
    // for the prior SWAP's 325-cycle remainder and incomplete boundary work.
    // This is an eligibility bound, not an alternative geometry timing model.
    static constexpr std::size_t MaxDeferred = 4096;
    static constexpr unsigned MaxDeferredCost = 30000;
    static unsigned parameters(std::uint8_t tag)
    {
        switch (tag) {
        case 0x16: case 0x18: return 16;
        case 0x17: case 0x19: return 12;
        case 0x1a: return 9;
        case 0x1b: case 0x1c: case 0x70: return 3;
        case 0x23: case 0x71: return 2;
        case 0x34: return 32;
        default: return 1;
        }
    }
    static unsigned deferred_cost(std::uint8_t tag)
    {
        // GPU3D's Delayed4/6/8 helpers wait at most 8 cycles: both normal
        // and vertex pipelines are bounded by 7. Material writes add 3,
        // light color adds 1, and lighting adds at most 4 (four lights).
        // None of these commands waits for polygon completion. Keep the
        // conservative bounds below for vertices and matrix/stack work.
        switch (tag) {
        case 0x00: case 0x10: case 0x20: case 0x21: case 0x22:
        case 0x29: case 0x2a: case 0x2b: case 0x30: case 0x31:
        case 0x33: case 0x41: case 0x60:
            return 16;
        default: break;
        }
        const auto count = parameters(tag);
        // Vertex slots are bounded by the 35-cycle polygon pipeline and
        // nine-cycle slot advances. The exhaustive replay timing audit
        // covers all pipeline delays and slot masks: at most 47 cycles per
        // complete vertex, including both VTX_16 words. Keep 64 cycles of
        // allowance. An incomplete two-word VTX_16 remains busy and cannot
        // publish a fast snapshot; only complete command work is eligible.
        // All matrix modes and pipeline delays take at most 43 cycles for
        // stack/identity commands and 72 for a complete matrix transform.
        // Keep 64/80 cycles respectively. Dividing among parameter words
        // is conservative for complete commands; partial commands remain
        // busy and cannot publish a fast snapshot.
        const auto cycles = tag == 0x50 || tag == 0x70 ? 512u :
            tag >= 0x11 && tag <= 0x15 ? 64u :
            tag >= 0x16 && tag <= 0x1c ? 80u :
            tag >= 0x23 && tag <= 0x28 ? 64u : 128u;
        return (cycles + count - 1u) / count;
    }
    // A second Kart fence can arrive with only part of a primitive
    // remaining. Charge each polygon's entire lifetime once, rather
    // than charging the same blocked vertex slots to every vertex.
    // Initial pipeline debt fits in the existing 2768-clock reserve.
    bool boundedKartTail(unsigned mode, unsigned vertices) const
    {
        if (mode > 3 || vertices >= 3 + (mode & 1)) return false;
        unsigned cost = 7; // an outstanding normal
        for (std::size_t i = 0; i < deferred_.size(); ++i) {
            const auto op = deferred_[i].tag;
            if (op >= 0x23 && op <= 0x28) {
                if (op == 0x23) {
                    if (++i >= deferred_.size() || deferred_[i].tag != op) return false;
                    ++cost;
                }
                cost += 4; // issue and SubmitVertex
                if (++vertices == 3 + (mode & 1)) {
                    // PolygonPipeline <= 35. NextVertexSlot can advance
                    // up to ten more clocks on the final slot boundary.
                    cost += 45;
                    vertices = mode >= 2 ? 2 : 0;
                }
            } else if (op == 0x21) {
                // Issue plus four lights and the next normal delay.
                // The first delayed command consumes and clears it.
                cost += 12;
            } else if (op == 0x22) {
                ++cost;
            } else if (op == 0x40) {
                mode = deferred_[i].value & 3;
                vertices = 0;
                cost += 8;
            } else if (op == 0x20 || op == 0x41) {
                cost += 8;
            } else {
                if (op >= 0x50 && op != 0x60) return false;
                cost += deferred_cost(op);
            }
            if (cost > MaxDeferredCost) return false;
        }
        return true;
    }
    bool kart_tail_fits_ = false;
    void drain()
    {
        unsigned remaining = kart_tail_fits_ ? deferred_cost_ : MaxDeferredCost;
        kart_tail_fits_ = false;
        while (valid_ && enabled_ && !swapped_ && deferred_head_ < deferred_.size()) {
            if (kart_backlog_) {
                const unsigned charge = deferred_cost(deferred_[deferred_head_].tag);
                if (charge > remaining) break;
                remaining -= charge;
            }
            const auto cmd = deferred_[deferred_head_++];
            deferred_cost_ -= deferred_cost(cmd.tag);
            execute(cmd.tag, cmd.value);
        }
        if (deferred_head_ == deferred_.size()) { deferred_.clear(); deferred_head_ = 0; }
    }
    void execute(std::uint8_t tag, std::uint32_t value)
    {
        const auto count = parameters(tag);
        if (partial_count_ && partial_tag_ != tag) {
            invalid_reason_ = 2; invalid_tag_ = tag; invalid_partial_ = partial_tag_;
            invalidate(); return;
        }
        if (count > 1) {
            partial_tag_ = tag;
            params_[partial_count_++] = static_cast<melonDS::s32>(value);
            if (partial_count_ < count) return;
            partial_count_ = 0;
        } else params_[0] = static_cast<melonDS::s32>(value);

        auto& current = mode_ == 0 ? projection_ : mode_ == 3 ? texture_ : position_;
        switch (tag) {
        case 0x10:
            player_request_ = mode_ == 2u && value == 0x4e340000u;
            mode_ = value & 3u; break;
        case 0x11:
            if (mode_ == 0) {
                if (projection_sp_) status_ |= 0x8000u;
                projection_stack_ = projection_; projection_sp_ ^= 1u;
            } else if (mode_ == 3) {
                if (texture_sp_) status_ |= 0x8000u;
                texture_stack_ = texture_; texture_sp_ ^= 1u;
            } else {
                if (position_sp_ > 30) status_ |= 0x8000u;
                position_stack_[position_sp_ & 31u] = position_;
                vector_stack_[position_sp_ & 31u] = vector_;
                position_sp_ = (position_sp_ + 1u) & 63u;
            }
            break;
        case 0x12:
            if (mode_ == 0) {
                if (!projection_sp_) status_ |= 0x8000u;
                projection_sp_ ^= 1u; projection_ = projection_stack_;
            } else if (mode_ == 3) {
                if (!texture_sp_) status_ |= 0x8000u;
                texture_sp_ ^= 1u; texture_ = texture_stack_;
            } else {
                position_sp_ = (position_sp_ - value) & 63u;
                if (position_sp_ > 30) status_ |= 0x8000u;
                position_ = position_stack_[position_sp_ & 31u];
                vector_ = vector_stack_[position_sp_ & 31u];
            }
            break;
        case 0x13:
            if (mode_ == 0) projection_stack_ = projection_;
            else if (mode_ == 3) texture_stack_ = texture_;
            else {
                const auto index = value & 31u;
                if (index > 30) status_ |= 0x8000u;
                position_stack_[index] = position_; vector_stack_[index] = vector_;
            }
            break;
        case 0x14:
            if (mode_ == 0) projection_ = projection_stack_;
            else if (mode_ == 3) texture_ = texture_stack_;
            else {
                const auto index = value & 31u;
                if (index > 30) status_ |= 0x8000u;
                position_ = position_stack_[index]; vector_ = vector_stack_[index];
            }
            break;
        case 0x15:
            melonDS::MatrixLoadIdentity(current.data());
            if (mode_ == 2) melonDS::MatrixLoadIdentity(vector_.data());
            break;
        case 0x16: matrix_op(melonDS::MatrixLoad4x4); break;
        case 0x17: matrix_op(melonDS::MatrixLoad4x3); break;
        case 0x18: matrix_op(melonDS::MatrixMult4x4); break;
        case 0x19:
            if (mode_ == 2 && material_vector_ && params_[0] == 0x4e485233)
                melonDS::ResolveMapHand(true, params_.data(), position_stack_[3].data());
            matrix_op(melonDS::MatrixMult4x3);
            break;
        case 0x1a: {
            melonDS::s32 rows[9];
            if (mode_ == 3 && melonDS::ResolveMaterialVector(
                    material_vector_, params_.data(), vector_.data(), rows)) {
                if (material_count_ < 3) ++material_count_;
                melonDS::MatrixMult3x3(texture_.data(), rows);
            } else
                matrix_op(melonDS::MatrixMult3x3);
            break;
        }
        case 0x1b: melonDS::MatrixScale(current.data(), params_.data()); break;
        case 0x1c: matrix_op(melonDS::MatrixTranslate); break;
        case 0x29: polygon_attr_ = value; break;
        case 0x40: current_polygon_attr_ = polygon_attr_; break;
        case 0x50:
            heavy_materials_ = material_count_ >= 3;
            material_count_ = 0;
            swapped_ = true;
            break;
        case 0x70: {
            const auto matrix = clip();
            const bool farClip = (current_polygon_attr_ & 0x1000u) != 0;
            const auto compute = [&] { return gx_box_test(matrix, params_.data(), farClip); };
            const bool visible = reuse_boxes_ ? box_history_.result(matrix.data(), params_.data(), farClip, compute) : compute();
            status_ = (status_ & ~2u) | (visible ? 2u : 0u);
            break;
        }
        default: break; // Vertex/texture/lighting/test commands do not change matrices.
        }
    }
    void matrix_op(void (*op)(melonDS::s32*, melonDS::s32*))
    {
        auto& current = mode_ == 0 ? projection_ : mode_ == 3 ? texture_ : position_;
        op(current.data(), params_.data());
        if (mode_ == 2) op(vector_.data(), params_.data());
    }
    melonDS::NDS4MiSTerBoxHistory box_history_;
    bool reuse_boxes_ = false;
    Matrix projection_, position_, vector_, texture_, projection_stack_, texture_stack_;
    std::array<Matrix, 32> position_stack_, vector_stack_;
    std::array<melonDS::s32, 32> params_ {};
    std::vector<Command> deferred_;
    std::size_t deferred_head_ = 0;
    unsigned deferred_cost_ = 0;
    unsigned mode_ = 0, projection_sp_ = 0, position_sp_ = 0, texture_sp_ = 0;
    unsigned partial_count_ = 0, partial_tag_ = 0;
    std::uint32_t status_ = 0;
    std::uint32_t polygon_attr_ = 0, current_polygon_attr_ = 0;
    unsigned invalid_reason_ = 0, invalid_tag_ = 0, invalid_partial_ = 0, deferred_peak_ = 0;
    bool kart_backlog_ = false;
    bool material_vector_ = false;
    std::uint8_t material_count_ = 0;
    bool heavy_materials_ = false;
    bool player_request_ = false;
    bool enabled_ = true, swapped_ = false, valid_ = true;
};
}
