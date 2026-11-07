// Standalone platform probe: no game data, guest execution, or game rendering.
#include <SDL3/SDL.h>
#include <SDL3/SDL_metal.h>
#include <AppKit/AppKit.h>
#include <QuartzCore/CAMetalLayer.h>
#include <volk.h>
#include <cstdio>
#include <cstring>

#include "EngineFactoryVk.h"
#include "RenderDeviceVk.h"
#include "RefCntAutoPtr.hpp"
#include "MacOSNativeWindow.h"

using namespace Diligent;

extern "C" unsigned cosmicr_probe_present_count();
extern "C" unsigned cosmicr_probe_present_failure_count();

static unsigned errors = 0;
static void DILIGENT_CALL_TYPE Message(DEBUG_MESSAGE_SEVERITY severity, const Char* message,
                                       const Char*, const Char*, int) {
  std::fprintf(stderr, "diligent severity=%d %s\n", int(severity), message ? message : "");
  if (severity >= DEBUG_MESSAGE_SEVERITY_ERROR) ++errors;
}

int main() {
  @autoreleasepool {
    if (!SDL_Init(SDL_INIT_VIDEO)) {
      std::fprintf(stderr, "SDL_Init: %s\n", SDL_GetError());
      return 1;
    }
    SDL_Window* window = SDL_CreateWindow("cosmicR Diligent platform probe", 1280, 720,
                                           SDL_WINDOW_HIDDEN | SDL_WINDOW_HIGH_PIXEL_DENSITY |
                                               SDL_WINDOW_RESIZABLE);
    if (!window) {
      std::fprintf(stderr, "SDL_CreateWindow: %s\n", SDL_GetError());
      SDL_Quit();
      return 1;
    }
    int logical_x = 0, logical_y = 0, pixels_x = 0, pixels_y = 0;
    SDL_GetWindowSize(window, &logical_x, &logical_y);
    SDL_GetWindowSizeInPixels(window, &pixels_x, &pixels_y);
    if (pixels_x > 0 && pixels_y > 0 && (pixels_x != 2560 || pixels_y != 1440)) {
      SDL_SetWindowSize(window, 2560 * logical_x / pixels_x, 1440 * logical_y / pixels_y);
      SDL_SyncWindow(window);
    }
    SDL_MetalView view = SDL_Metal_CreateView(window);
    if (!view || !SDL_Metal_GetLayer(view)) {
      std::fprintf(stderr, "SDL Metal view/layer unavailable: %s\n", SDL_GetError());
      if (view) SDL_Metal_DestroyView(view);
      SDL_DestroyWindow(window);
      SDL_Quit();
      return 1;
    }
    SDL_GetWindowSizeInPixels(window, &pixels_x, &pixels_y);
    std::printf("window_pixels=%dx%d hidden=1 nsview=%p layer=%p\n", pixels_x, pixels_y,
                view, SDL_Metal_GetLayer(view));
    int result = 1;
    {
      IEngineFactoryVk* factory = GetEngineFactoryVk();
      if (factory) {
        factory->SetMessageCallback(Message);
        EngineVkCreateInfo info;
        info.EnableValidation = false;
        info.Features.IndependentBlend = DEVICE_FEATURE_STATE_ENABLED;
        info.Features.DepthClamp = DEVICE_FEATURE_STATE_OPTIONAL;
        info.Features.DepthBiasClamp = DEVICE_FEATURE_STATE_OPTIONAL;
        info.Features.WireframeFill = DEVICE_FEATURE_STATE_OPTIONAL;
        info.Features.TextureCompressionBC = DEVICE_FEATURE_STATE_OPTIONAL;
        info.Features.OcclusionQueries = DEVICE_FEATURE_STATE_OPTIONAL;
        info.Features.DurationQueries = DEVICE_FEATURE_STATE_OPTIONAL;
        info.Features.AsyncShaderCompilation = DEVICE_FEATURE_STATE_OPTIONAL;
        info.NumAsyncShaderCompilationThreads = 4;
        info.DynamicHeapSize = 256 << 20;
        info.DynamicHeapPageSize = 1 << 20;
        IRenderDevice* raw_device = nullptr;
        IDeviceContext* raw_context = nullptr;
        factory->CreateDeviceAndContextsVk(info, &raw_device, &raw_context);
        RefCntAutoPtr<IRenderDevice> device;
        RefCntAutoPtr<IDeviceContext> context;
        device.Attach(raw_device);
        context.Attach(raw_context);
        if (device && context) {
          const auto& features = device->GetDeviceInfo().Features;
          std::printf("enabled_features independent_blend=%d depth_clamp=%d depth_bias_clamp=%d "
                      "wireframe=%d bc=%d occlusion=%d duration=%d async_shaders=%d\n",
                      int(features.IndependentBlend), int(features.DepthClamp),
                      int(features.DepthBiasClamp), int(features.WireframeFill),
                      int(features.TextureCompressionBC), int(features.OcclusionQueries),
                      int(features.DurationQueries), int(features.AsyncShaderCompilation));
          RefCntAutoPtr<IRenderDeviceVk> vk_device(device, IID_RenderDeviceVk);
          VkPhysicalDeviceDriverProperties driver{VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES};
          VkPhysicalDeviceProperties2 properties{VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2};
          properties.pNext = &driver;
          if (vk_device && vkGetPhysicalDeviceProperties2) {
            vkGetPhysicalDeviceProperties2(vk_device->GetVkPhysicalDevice(), &properties);
            std::printf("driver_name=%s driver_info=%s device=%s\n", driver.driverName,
                        driver.driverInfo, properties.properties.deviceName);
          }
          SwapChainDesc desc;
          desc.ColorBufferFormat = TEX_FORMAT_RGBA8_UNORM;
          desc.DepthBufferFormat = TEX_FORMAT_UNKNOWN;
          desc.BufferCount = 3;
          RefCntAutoPtr<ISwapChain> swapchain;
          MacOSNativeWindow native_window{view};
          factory->CreateSwapChainVk(device, context, desc, native_window, &swapchain);
          if (swapchain) {
            const auto& actual = swapchain->GetDesc();
            std::printf("swapchain_pixels=%ux%u\n", actual.Width, actual.Height);
            bool initial_size_ok = actual.Width == 2560 && actual.Height == 1440;
            auto present_synthetic_clear = [&]() {
              ITextureView* target = swapchain->GetCurrentBackBufferRTV();
              if (!target) return false;
              const float color[] = {0.12f, 0.19f, 0.24f, 1.f};
              context->SetRenderTargets(1, &target, nullptr, RESOURCE_STATE_TRANSITION_MODE_TRANSITION);
              context->ClearRenderTarget(target, color, RESOURCE_STATE_TRANSITION_MODE_TRANSITION);
              swapchain->Present(0);
              context->Flush();
              return true;
            };
            bool present_ok = present_synthetic_clear();
            SDL_GetWindowSize(window, &logical_x, &logical_y);
            SDL_GetWindowSizeInPixels(window, &pixels_x, &pixels_y);
            if (pixels_x > 0 && pixels_y > 0) {
              SDL_SetWindowSize(window, 1920 * logical_x / pixels_x, 1080 * logical_y / pixels_y);
              SDL_SyncWindow(window);
              SDL_GetWindowSizeInPixels(window, &pixels_x, &pixels_y);
              swapchain->Resize(pixels_x, pixels_y);
              std::printf("resized_window_pixels=%dx%d swapchain_pixels=%ux%u\n", pixels_x,
                          pixels_y, swapchain->GetDesc().Width, swapchain->GetDesc().Height);
              bool resize_ok = pixels_x == 1920 && pixels_y == 1080 &&
                               swapchain->GetDesc().Width == 1920 && swapchain->GetDesc().Height == 1080;
              present_ok = present_synthetic_clear() && present_ok;
              context->WaitForIdle();
              swapchain.Release();
              SDL_GetWindowSize(window, &logical_x, &logical_y);
              SDL_GetWindowSizeInPixels(window, &pixels_x, &pixels_y);
              if (pixels_x > 0 && pixels_y > 0)
                SDL_SetWindowSize(window, 2560 * logical_x / pixels_x, 1440 * logical_y / pixels_y);
              SDL_SyncWindow(window);
              SDL_GetWindowSizeInPixels(window, &pixels_x, &pixels_y);
              factory->CreateSwapChainVk(device, context, desc, native_window, &swapchain);
              bool recreate_ok = swapchain && pixels_x == 2560 && pixels_y == 1440 &&
                                 swapchain->GetDesc().Width == 2560 && swapchain->GetDesc().Height == 1440;
              std::printf("recreated_swapchain_pixels=%ux%u\n", swapchain ? swapchain->GetDesc().Width : 0,
                          swapchain ? swapchain->GetDesc().Height : 0);
              present_ok = recreate_ok && present_synthetic_clear() && present_ok;
              result = initial_size_ok && resize_ok && recreate_ok && present_ok &&
                               !std::strcmp(driver.driverName, "KosmicKrisp") && errors == 0 ? 0 : 2;
            }
            std::printf("synthetic_clear_present_calls=%d\n", present_ok ? 3 : 0);
            context->WaitForIdle();
            std::printf("vulkan_present_count=%u vulkan_present_failures=%u\n",
                        cosmicr_probe_present_count(), cosmicr_probe_present_failure_count());
            if (cosmicr_probe_present_count() != 3 || cosmicr_probe_present_failure_count() != 0)
              result = 2;
          }
        }
      }
    }
    SDL_Metal_DestroyView(view);
    SDL_DestroyWindow(window);
    SDL_Quit();
    return result;
  }
}
