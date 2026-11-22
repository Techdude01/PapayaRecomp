#include "launcher_platform.h"
#import <AppKit/AppKit.h>
#import <QuartzCore/CAMetalLayer.h>
#include <fstream>
#include <sstream>
#include <vector>
#include <mach-o/dyld.h>

namespace cosmic::launcher {
static bool g_initial_process_hud = [] {
  const char* env = std::getenv("MTL_HUD_ENABLED");
  return env && (env[0] == '1' || env[0] == 't' || env[0] == 'T');
}();

bool InitialProcessMetalHud() {
  return g_initial_process_hud;
}

bool ConfigureMetalHudLayer(void* opaque_layer, bool enabled, bool primary) {
  if (![NSThread isMainThread]) return false;
  CAMetalLayer* layer = (__bridge CAMetalLayer*)opaque_layer;
  if (![layer isKindOfClass:[CAMetalLayer class]]) return false;
  if (@available(macOS 13.0, *)) {
    if (enabled) {
      layer.developerHUDProperties = @{
        @"mode": @"default",
        @"logging": @"default"
      };
    } else {
      layer.developerHUDProperties = @{
        @"mode": @"disabled"
      };
    }
    return true;
  }
  return false;
}
namespace {
void CollectLayers(CALayer* layer, NSMutableArray<CAMetalLayer*>* layers) {
  if ([layer isKindOfClass:[CAMetalLayer class]] && ![layers containsObject:layer]) [layers addObject:(CAMetalLayer*)layer];
  for (CALayer* child in layer.sublayers) CollectLayers(child, layers);
}
void CollectViews(NSView* view, NSMutableArray<CAMetalLayer*>* layers) {
  CollectLayers(view.layer, layers);
  for (NSView* child in view.subviews) CollectViews(child, layers);
}
}
bool SetMetalHudVisible(void* native_view, bool enabled) {
  if (!native_view || ![NSThread isMainThread]) return false;
  @autoreleasepool {
    NSView* view = (__bridge NSView*)native_view;
    NSMutableArray<CAMetalLayer*>* layers = [NSMutableArray array];
    CollectViews(view, layers);
    if (!layers.count) return false;
    // Native Metal attaches a child NSView with its own CAMetalLayer on top of
    // the SDK content view; NativeX replaces view.layer directly. Prefer a
    // child subview's CAMetalLayer (Native Metal) over view.layer (NativeX),
    // and fall back to layers.firstObject (SDK pre-handoff).
    CAMetalLayer* child_subview_layer = nil;
    for (NSView* subview in view.subviews) {
      if ([subview.layer isKindOfClass:[CAMetalLayer class]]) {
        child_subview_layer = (CAMetalLayer*)subview.layer;
      }
    }
    CAMetalLayer* primary = child_subview_layer
        ? child_subview_layer
        : ([view.layer isKindOfClass:[CAMetalLayer class]] ? (CAMetalLayer*)view.layer : layers.firstObject);
    for (CAMetalLayer* layer in layers)
      if (!ConfigureMetalHudLayer((__bridge void*)layer, enabled && layer == primary, layer == primary)) return false;
    return true;
  }
}
std::optional<std::filesystem::path> ChooseGameFolder() {
  @autoreleasepool {
    NSOpenPanel* panel = [NSOpenPanel openPanel];
    [panel setTitle:@"Choose your Cosmic Destruction game folder"];
    [panel setCanChooseDirectories:YES];
    [panel setCanChooseFiles:NO];
    [panel setAllowsMultipleSelection:NO];
    [panel setCanCreateDirectories:NO];
    if ([panel runModal] != NSModalResponseOK) return {};
    const char* path = [[[panel URLs] firstObject] fileSystemRepresentation];
    return path ? std::optional<std::filesystem::path>(path) : std::nullopt;
  }
}

void SaveMetalHudPreference(bool enable) {
  const char* home = std::getenv("HOME");
  if (!home) return;
  auto config_path = std::filesystem::path(home) / "Library/Application Support/cosmicR/config.toml";
  try {
    std::string content;
    if (std::filesystem::exists(config_path)) {
      std::ifstream in(config_path);
      std::stringstream ss;
      ss << in.rdbuf();
      content = ss.str();
    }
    size_t pos = content.find("metal_hud");
    if (pos != std::string::npos) {
      size_t end = content.find('\n', pos);
      content.replace(pos, end - pos, std::string("metal_hud = ") + (enable ? "true" : "false"));
    } else {
      size_t vid = content.find("[video]");
      if (vid != std::string::npos) {
        content.insert(vid + 7, std::string("\nmetal_hud = ") + (enable ? "true" : "false"));
      } else {
        content += std::string("\n[video]\nmetal_hud = ") + (enable ? "true" : "false") + "\n";
      }
    }
    std::ofstream out(config_path);
    out << content;
  } catch (...) {}
}

void RestartApplication() {
  RelaunchWithMetalHud(false, false);
}

void RelaunchWithMetalHud(bool enable_metal_hud, bool skip_launcher) {
  @autoreleasepool {
    NSString* exePath = [[NSBundle mainBundle] executablePath];
    if (!exePath) {
      char path[1024];
      uint32_t size = sizeof(path);
      if (_NSGetExecutablePath(path, &size) == 0) {
        exePath = [NSString stringWithUTF8String:path];
      }
    }
    if (!exePath) return;

    if (enable_metal_hud) {
      setenv("MTL_HUD_ENABLED", "1", 1);
    } else {
      setenv("MTL_HUD_ENABLED", "0", 1);
    }
    setenv("COSMICR_HUD_CONTROL", "active", 1);

    NSMutableArray* args = [NSMutableArray arrayWithObject:exePath];
    NSArray* currentArgs = [[NSProcessInfo processInfo] arguments];
    for (NSUInteger i = 1; i < [currentArgs count]; ++i) {
      NSString* arg = [currentArgs objectAtIndex:i];
      if (![arg hasPrefix:@"--cosmic_launcher="] &&
          ![arg hasPrefix:@"--cosmic.launcher="] &&
          ![arg hasPrefix:@"--native_x_renderer="] &&
          ![arg hasPrefix:@"--nxr.enabled="]) {
        [args addObject:arg];
      }
    }
    if (skip_launcher) {
      [args addObject:@"--cosmic.launcher=false"];
    }

    std::vector<char*> c_argv;
    for (NSString* str in args) {
      c_argv.push_back(const_cast<char*>([str UTF8String]));
    }
    c_argv.push_back(nullptr);

    execv([exePath fileSystemRepresentation], c_argv.data());

    // Fallback if execv fails:
    NSTask* task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:exePath];
    task.arguments = [args subarrayWithRange:NSMakeRange(1, [args count] - 1)];
    [task launch];
    exit(0);
  }
}

void* ContentViewFromNativeWindow(void* ns_window) {
  if (!ns_window) return nullptr;
  @autoreleasepool {
    NSWindow* win = (__bridge NSWindow*)ns_window;
    NSView* view = [win contentView];
    return (__bridge void*)view;
  }
}

void GetWindowSizes(void* ns_window, uint32_t& phys_w, uint32_t& phys_h,
                    uint32_t& log_w, uint32_t& log_h) {
  phys_w = phys_h = log_w = log_h = 0;
  if (!ns_window) return;
  @autoreleasepool {
    NSWindow* win = (__bridge NSWindow*)ns_window;
    NSView* view = [win contentView];
    if (!view) return;
    const NSRect bounds = [view bounds];
    const NSRect backing = [view convertRectToBacking:bounds];
    log_w = bounds.size.width > 0 ? static_cast<uint32_t>(bounds.size.width + 0.5) : 0;
    log_h = bounds.size.height > 0 ? static_cast<uint32_t>(bounds.size.height + 0.5) : 0;
    phys_w = backing.size.width > 0 ? static_cast<uint32_t>(backing.size.width + 0.5) : 0;
    phys_h = backing.size.height > 0 ? static_cast<uint32_t>(backing.size.height + 0.5) : 0;
  }
}

bool SetWindowLogicalSize(void* ns_window, uint32_t w, uint32_t h) {
  if (!ns_window || w == 0 || h == 0) return false;
  @autoreleasepool {
    NSWindow* win = (__bridge NSWindow*)ns_window;
    if (([win styleMask] & NSWindowStyleMaskFullScreen) != 0) {
      return true;
    }
    const NSPoint origin = [win frame].origin;
    [win setContentSize:NSMakeSize(static_cast<CGFloat>(w), static_cast<CGFloat>(h))];
    [win setFrameOrigin:origin];
    return true;
  }
}

void SetWindowTitle(void* ns_window, const char* title) {
  if (!ns_window || !title) return;
  @autoreleasepool {
    NSWindow* win = (__bridge NSWindow*)ns_window;
    [win setTitle:[NSString stringWithUTF8String:title]];
  }
}

void ShowHostWindow(void* ns_window, bool fullscreen) {
  if (!ns_window) return;
  @autoreleasepool {
    NSWindow* win = (__bridge NSWindow*)ns_window;
    [win makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    if (fullscreen && (([win styleMask] & NSWindowStyleMaskFullScreen) == 0)) {
      [win toggleFullScreen:nil];
    }
  }
}

}  // namespace cosmic::launcher
