#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <cstdio>
int main(int argc, char** argv) { @autoreleasepool {
  if (argc != 2) return 2;
  id<MTLDevice> device = MTLCreateSystemDefaultDevice();
  if (!device) { std::fprintf(stderr, "No Metal device\n"); return 1; }
  NSError* error = nil;
  id<MTLLibrary> library = [device newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&error];
  if (!library) { std::fprintf(stderr, "%s\n", error.description.UTF8String); return 1; }
  std::printf("device=%s\n", device.name.UTF8String);
  bool fragment = false;
  for (NSString* name in library.functionNames) {
    id<MTLFunction> function = [library newFunctionWithName:name];
    std::printf("function=%s type=%lu\n", name.UTF8String, (unsigned long)function.functionType);
    fragment |= function.functionType == MTLFunctionTypeFragment;
  }
  return fragment ? 0 : 1;
}}
