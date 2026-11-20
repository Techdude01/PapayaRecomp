#include "VulkanUtilities/CommandBuffer.hpp"
#include "pass_targets.h"
#include <rex/cvar.h>
#include <iostream>
#include <stdexcept>

static unsigned viewports = 0, scissors = 0;
static unsigned descriptor_binds = 0;
static unsigned begin_renderings = 0, end_renderings = 0, vk_draws = 0;
static void VKAPI_PTR Descriptors(VkCommandBuffer, VkPipelineBindPoint, VkPipelineLayout, uint32_t,
                                 uint32_t, const VkDescriptorSet*, uint32_t, const uint32_t*) { ++descriptor_binds; }
static void VKAPI_PTR Viewport(VkCommandBuffer, uint32_t, uint32_t, const VkViewport*) { ++viewports; }
static void VKAPI_PTR Scissor(VkCommandBuffer, uint32_t, uint32_t, const VkRect2D*) { ++scissors; }
static void VKAPI_PTR Pipeline(VkCommandBuffer, VkPipelineBindPoint, VkPipeline) {}
static void VKAPI_PTR BeginRenderingStub(VkCommandBuffer, const VkRenderingInfoKHR*) { ++begin_renderings; }
static void VKAPI_PTR EndRenderingStub(VkCommandBuffer) { ++end_renderings; }
static void VKAPI_PTR DrawStub(VkCommandBuffer, uint32_t, uint32_t, uint32_t, uint32_t) { ++vk_draws; }
static void Check(bool value, const char* message) { if (!value) throw std::runtime_error(message); }

int main() {
    // Exercise the actual Vulkan recording boundary with stubbed driver entry points.
    vkCmdSetViewport = Viewport;
    vkCmdSetScissor = Scissor;
    vkCmdBindPipeline = Pipeline;
    vkCmdBindDescriptorSets = Descriptors;
    VulkanUtilities::CommandBuffer commands;
    const auto buffer = reinterpret_cast<VkCommandBuffer>(uintptr_t{1});
    commands.SetViewportScissorFiltering(true);
    commands.SetVkCmdBuffer(buffer, ~0u, ~0u);
    VkViewport vp{0, 0, 1280, 720, 0, 1};
    VkRect2D rect{{0, 0}, {1280, 720}};
    auto set = [&] { commands.SetViewports(0, 1, &vp); commands.SetScissorRects(0, 1, &rect); };
    set(); set();
    Check(viewports == 1 && scissors == 1, "identical commands must be filtered");
    vp.minDepth = 0.25f; rect.offset.x = 1;
    set();
    Check(viewports == 2 && scissors == 2, "depth and offset changes must be recorded");
    commands.InvalidateState(); set();
    Check(viewports == 3 && scissors == 3, "external recording must invalidate both caches");
    commands.Reset(); commands.SetVkCmdBuffer(buffer, ~0u, ~0u); set();
    Check(viewports == 4 && scissors == 4, "new command buffer must establish its own state");
    commands.SetViewports(1, 1, &vp); commands.SetScissorRects(1, 1, &rect); set();
    Check(viewports == 6 && scissors == 6, "partial updates must conservatively invalidate caches");
    commands.BindGraphicsPipeline(reinterpret_cast<VkPipeline>(uintptr_t{2})); set();
    Check(viewports == 6 && scissors == 7, "pipeline switch must re-establish dynamic scissors");
    commands.SetViewportScissorFiltering(false); set(); set();
    Check(viewports == 8 && scissors == 9, "disabled policy must preserve every call");
    commands.SetDescriptorBindingFiltering(true);
    const auto layout = reinterpret_cast<VkPipelineLayout>(uintptr_t{3});
    VkDescriptorSet sets[9]{};
    sets[0] = reinterpret_cast<VkDescriptorSet>(uintptr_t{4});
    uint32_t offset = 256;
    auto bind = [&] { commands.BindDescriptorSets(VK_PIPELINE_BIND_POINT_GRAPHICS, layout, 0, 1, sets, 1, &offset); };
    bind(); bind();
    Check(descriptor_binds == 1, "exact descriptor binds must be filtered");
    offset += 256; bind();
    Check(descriptor_binds == 2, "changed dynamic offsets must always be bound");
    sets[0] = reinterpret_cast<VkDescriptorSet>(uintptr_t{5}); bind();
    Check(descriptor_binds == 3, "changed descriptor sets must always be bound");
    commands.BindGraphicsPipeline(reinterpret_cast<VkPipeline>(uintptr_t{6})); bind();
    Check(descriptor_binds == 4, "pipeline change must invalidate descriptor memo");
    commands.InvalidateState(); bind();
    Check(descriptor_binds == 5, "external recording must invalidate descriptor memo");
    commands.Reset(); commands.SetVkCmdBuffer(buffer, ~0u, ~0u); bind();
    Check(descriptor_binds == 6, "new command buffer must bind its own descriptors");
    commands.BindDescriptorSets(VK_PIPELINE_BIND_POINT_GRAPHICS, layout, 0, 9, sets);
    commands.BindDescriptorSets(VK_PIPELINE_BIND_POINT_GRAPHICS, layout, 0, 9, sets);
    bind();
    Check(descriptor_binds == 9, "oversized binds must bypass and invalidate memo");
    commands.SetDescriptorBindingFiltering(false); bind(); bind();
    Check(descriptor_binds == 11, "disabled descriptor policy must forward every bind");

    // Pass Census verification:
    vkCmdBeginRenderingKHR = BeginRenderingStub;
    vkCmdEndRenderingKHR = EndRenderingStub;
    vkCmdDraw = DrawStub;

    VkRenderingInfoKHR ri{};
    commands.BindGraphicsPipeline(reinterpret_cast<VkPipeline>(uintptr_t{2}));
    commands.BeginRendering(ri, 0x1000);
    Check(commands.IsInRenderScope(), "must be in render scope after BeginRendering");
    commands.Draw(3, 1, 0, 0);
    commands.EndRenderScope(VulkanUtilities::RenderScopeEndReason::kTransition);
    Check(!commands.IsInRenderScope(), "must not be in render scope after EndRenderScope");

    const auto& c1 = commands.GetPassCensus();
    Check(c1.passes == 1, "expected 1 pass");
    Check(c1.draws == 1, "expected 1 draw");
    Check(c1.ends[uint32_t(VulkanUtilities::RenderScopeEndReason::kTransition)] == 1, "expected 1 transition end");
    Check(c1.one_draw_passes == 1, "expected 1 one-draw pass");

    // Resume the exact same attachment key (0x1000):
    commands.BeginRendering(ri, 0x1000);
    const auto& c2 = commands.GetPassCensus();
    Check(c2.passes == 2, "expected 2 passes");
    Check(c2.resumes == 1, "expected 1 resume");
    Check(c2.resumes_by_reason[uint32_t(VulkanUtilities::RenderScopeEndReason::kTransition)] == 1,
          "expected transition resume");
    // End with 0 draws:
    commands.EndRenderScope(VulkanUtilities::RenderScopeEndReason::kCopy);
    const auto& c3 = commands.GetPassCensus();
    Check(c3.zero_draw_passes == 1, "expected 1 zero-draw pass");
    Check(c3.ends[uint32_t(VulkanUtilities::RenderScopeEndReason::kCopy)] == 1, "expected 1 copy end");

    // Begin with different key (0x2000):
    commands.BeginRendering(ri, 0x2000);
    const auto& c4 = commands.GetPassCensus();
    Check(c4.passes == 3, "expected 3 passes");
    Check(c4.resumes == 1, "resumes must not increment for different key");
    // 2 draws:
    commands.Draw(3, 1, 0, 0);
    commands.Draw(3, 1, 0, 0);
    commands.EndRenderScope(VulkanUtilities::RenderScopeEndReason::kTargetChange);
    const auto& c5 = commands.GetPassCensus();
    Check(c5.multi_draw_passes == 1, "expected 1 multi-draw pass");
    Check(c5.ends[uint32_t(VulkanUtilities::RenderScopeEndReason::kTargetChange)] == 1, "expected 1 target_change end");

    // EndRenderScope when NOT in render scope must be a no-op:
    commands.EndRenderScope(VulkanUtilities::RenderScopeEndReason::kSubmit);
    const auto& c6 = commands.GetPassCensus();
    Check(c6.ends[uint32_t(VulkanUtilities::RenderScopeEndReason::kSubmit)] == 0,
          "inactive EndRenderScope must not record an end");

    commands.ReportPassCensus();

    // Redundant unbind elision verification:
    native_x_renderer::pass_targets::Invalidate();
    Check(!native_x_renderer::pass_targets::IsBound(nullptr), "null texture must not be bound");
    native_x_renderer::pass_targets::TakeStats();
    REXCVAR_SET(native_x_renderer_elide_redundant_unbinds, true);
    native_x_renderer::pass_targets::Unbind(nullptr);
    auto unbind_stats = native_x_renderer::pass_targets::TakeStats();
    Check(unbind_stats.binds == 0, "unbind when already unbound must be elided");
    REXCVAR_SET(native_x_renderer_elide_redundant_unbinds, false);

    std::cout << "Dynamic viewport/scissor recording, changes, resets and bypass passed.\n";
    std::cout << "Pass census begin, draw count, resume tracking, and inactive no-op passed.\n";
    std::cout << "Redundant pass_targets unbind elision passed.\n";
}
