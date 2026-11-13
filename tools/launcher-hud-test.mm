#include "launcher_platform.h"
#import <AppKit/AppKit.h>
#import <QuartzCore/CAMetalLayer.h>
#include <iostream>

int main() {
  @autoreleasepool {
    using namespace cosmic::launcher;
    CAMetalLayer* layer = [CAMetalLayer layer];
    layer.developerHUDProperties = @{@"custom-property":@"preserved"};
    if (!ConfigureMetalHudLayer((__bridge void*)layer,true,true) ||
        ![layer.developerHUDProperties[@"mode"] isEqual:@"main"]) return 1;
    if (!ConfigureMetalHudLayer((__bridge void*)layer,false,true) ||
        ![layer.developerHUDProperties[@"mode"] isEqual:@"disabled"] ||
        ![layer.developerHUDProperties[@"custom-property"] isEqual:@"preserved"]) return 2;
    if (ConfigureMetalHudLayer(nullptr,true,true)) return 3;
    // Exercise the SDK child-layer arrangement, followed by NativeX takeover.
    NSView* view = [[NSView alloc] initWithFrame:NSMakeRect(0,0,1280,800)];
    view.wantsLayer = YES;
    [view.layer addSublayer:layer];
    if (!SetMetalHudVisible((__bridge void*)view,true) ||
        ![layer.developerHUDProperties[@"mode"] isEqual:@"main"]) return 4;
    CAMetalLayer* native = [CAMetalLayer layer];
    [layer removeFromSuperlayer];
    [native addSublayer:layer]; view.layer = native;
    if (!SetMetalHudVisible((__bridge void*)view,true) ||
        ![native.developerHUDProperties[@"mode"] isEqual:@"main"] ||
        ![layer.developerHUDProperties[@"mode"] isEqual:@"disabled"]) return 5;
    if (!SetMetalHudVisible((__bridge void*)view,false) ||
        ![native.developerHUDProperties[@"mode"] isEqual:@"disabled"]) return 6;
    std::cout << "HUD layer enable, disable and handoff contracts passed; no game launched.\n";
  }
}
