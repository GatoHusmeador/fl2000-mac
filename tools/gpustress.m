// Test load: keeps the GPU busy with back-to-back compute work for a number of seconds. Usage: gpustress [seconds=60]
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
int main(int argc, char **argv) {
    @autoreleasepool {
        double secs = argc > 1 ? atof(argv[1]) : 60;
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice(); NSError *e = nil;
        NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\nkernel void burn(device float *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { float x = i * 0.001f; for (int k = 0; k < 4000; k++) x = fma(x, 1.0001f, sin(x)); o[i] = x; }\n";
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&e]; if (!lib) { NSLog(@"%@", e); return 1; }
        id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"burn"] error:&e];
        id<MTLCommandQueue> q = [dev newCommandQueue]; id<MTLBuffer> b = [dev newBufferWithLength:4 * 1048576 options:MTLResourceStorageModeShared];
        NSDate *end = [NSDate dateWithTimeIntervalSinceNow:secs];
        while ([end timeIntervalSinceNow] > 0) @autoreleasepool {
            id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
            [en setComputePipelineState:ps]; [en setBuffer:b offset:0 atIndex:0];
            [en dispatchThreads:MTLSizeMake(1048576, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
            [en endEncoding]; [cb commit]; [cb waitUntilCompleted];
        }
    }
    return 0;
}
