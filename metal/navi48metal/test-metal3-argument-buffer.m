// test-metal3-argument-buffer.m - real Metal 3 operation through an argument buffer.
//
// Build and run on the target Mac (keep the executable name "Resolve": the
// kernel's application allow-list keys off the process name):
//
//   clang -fobjc-arc -O1 -mmacosx-version-min=13.0 \
//     -framework Foundation -framework Metal \
//     -o /tmp/Resolve test-metal3-argument-buffer.m
//   /tmp/Resolve
//
// The test selects a Navi48Device from MTLCopyAllDevices(); an unrelated
// system GPU cannot make it pass. The kernel must admit the process (the
// existing "Resolve" allow-list entry is why the build command uses that
// name) and /private/tmp/n48m-off must be absent. Metal 3 is default-on for
// admitted applications unless one of the documented off switches is used.
//
// The test intentionally checks every layer separately: Metal 3 family,
// MTLArgumentBuffersTier2, nonzero MTLBuffer.gpuAddress, function-derived
// MTLArgumentEncoder, AIR metadata parsing, pipeline creation, dispatch and
// readback. A failure names the first layer that did not work.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <inttypes.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

enum {
    T3_OK = 0,
    T3_NO_DEVICE = 2,
    T3_NOT_METAL3 = 3,
    T3_NOT_TIER2 = 4,
    T3_NO_GPU_ADDRESS = 5,
    T3_LIBRARY = 6,
    T3_FUNCTION = 7,
    T3_ENCODER = 8,
    T3_ENCODE = 9,
    T3_PIPELINE = 10,
    T3_COMMAND = 11,
    T3_READBACK = 12,
    T3_NO_NAVI48 = 13,
};

static int fail(int code, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    fputs("FAIL: ", stderr);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
    return code;
}

static NSString *metal_error(NSError *error) {
    if (!error) return @"no NSError";
    return [NSString stringWithFormat:@"%@ (domain=%@ code=%ld)",
            error.localizedDescription ?: @"unknown error",
            error.domain ?: @"unknown domain",
            (long)error.code];
}

static uint64_t load_le64(const uint8_t *p) {
    uint64_t value = 0;
    for (unsigned i = 0; i < 8; i++) value |= (uint64_t)p[i] << (8u * i);
    return value;
}

int main(void) {
    @autoreleasepool {
        NSArray<id<MTLDevice>> *devices = MTLCopyAllDevices();
        if (!devices.count) return fail(T3_NO_DEVICE, "MTLCopyAllDevices returned no device");

        Class navi48Class = NSClassFromString(@"Navi48Device");
        id<MTLDevice> device = nil;
        printf("devices=%lu\n", (unsigned long)devices.count);
        for (id<MTLDevice> candidate in devices) {
            const char *className = object_getClassName(candidate);
            printf("device-class=%s name=%s\n",
                   className ?: "(unknown)", candidate.name.UTF8String ?: "(no name)");
            if (navi48Class && [candidate isKindOfClass:navi48Class]) device = candidate;
        }
        if (!device)
            return fail(T3_NO_NAVI48, "no Navi48Device was enumerated (driver admission or Metal 3 gate failed)");

        const BOOL metal3 = [device supportsFamily:MTLGPUFamilyMetal3];
        const MTLArgumentBuffersTier tier = device.argumentBuffersSupport;
        printf("selected=%s\n", device.name.UTF8String ?: "(no name)");
        printf("metal3=%d argumentBuffers=%lu gpuAddressAPI=%d\n",
               metal3 ? 1 : 0, (unsigned long)tier,
               [device respondsToSelector:@selector(newArgumentEncoderWithArguments:)] ? 1 : 0);
        if (!metal3)
            return fail(T3_NOT_METAL3, "%s does not report MTLGPUFamilyMetal3", device.name.UTF8String ?: "device");
        if (tier != MTLArgumentBuffersTier2)
            return fail(T3_NOT_TIER2, "argumentBuffersSupport=%lu, expected MTLArgumentBuffersTier2",
                        (unsigned long)tier);

        enum { COUNT = 64 };
        const uint32_t xorValue = 0xa5a5a5a5u;
        const uint32_t sentinel = 0xdeadbeefu;
        uint32_t inputValues[COUNT];
        uint32_t outputValues[COUNT];
        for (int i = 0; i < COUNT; i++) {
            inputValues[i] = 0x10000000u + (uint32_t)i;
            outputValues[i] = sentinel;
        }

        id<MTLBuffer> input = [device newBufferWithBytes:inputValues
                                                 length:sizeof inputValues
                                                options:MTLResourceStorageModeShared];
        id<MTLBuffer> output = [device newBufferWithBytes:outputValues
                                                  length:sizeof outputValues
                                                 options:MTLResourceStorageModeShared];
        if (!input || !output) return fail(T3_NO_GPU_ADDRESS, "buffer allocation failed");
        printf("input.gpuAddress=0x%" PRIx64 " output.gpuAddress=0x%" PRIx64 "\n",
               (uint64_t)input.gpuAddress, (uint64_t)output.gpuAddress);
        if (!input.gpuAddress || !output.gpuAddress)
            return fail(T3_NO_GPU_ADDRESS, "Metal 3 is advertised but a shared buffer has gpuAddress 0");

        NSString *source =
            @"#include <metal_stdlib>\n"
             "using namespace metal;\n"
             "struct N48Args {\n"
             "    device uint *input [[id(0)]];\n"
             "    device uint *output [[id(1)]];\n"
             "};\n"
             "kernel void n48_metal3_argbuf(device N48Args &args [[buffer(0)]],\n"
             "                              uint i [[thread_position_in_grid]]) {\n"
             "    args.output[i] = args.input[i] ^ 0xA5A5A5A5u;\n"
             "}\n";
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
        if (!library) return fail(T3_LIBRARY, "shader compilation failed: %s", metal_error(error).UTF8String);

        id<MTLFunction> function = [library newFunctionWithName:@"n48_metal3_argbuf"];
        if (!function) return fail(T3_FUNCTION, "newFunctionWithName returned nil");

        id<MTLArgumentEncoder> encoder = [function newArgumentEncoderWithBufferIndex:0];
        if (!encoder)
            return fail(T3_ENCODER, "function-derived MTLArgumentEncoder is nil (AIR metadata or hook failure)");
        printf("argumentEncoder.length=%lu alignment=%lu\n",
               (unsigned long)encoder.encodedLength, (unsigned long)encoder.alignment);
        if (encoder.encodedLength < 16 || !encoder.alignment ||
            (encoder.alignment & (encoder.alignment - 1)) ||
            encoder.encodedLength % encoder.alignment)
            return fail(T3_ENCODER, "argument encoder returned an invalid layout");

        id<MTLBuffer> arguments = [device newBufferWithLength:encoder.encodedLength
                                                      options:MTLResourceStorageModeShared];
        if (!arguments || !arguments.contents)
            return fail(T3_ENCODE, "argument-buffer allocation or CPU mapping failed");

        memset(arguments.contents, 0xa5, encoder.encodedLength);
        [encoder setArgumentBuffer:arguments offset:0];
        [encoder setBuffer:input offset:0 atIndex:0];
        [encoder setBuffer:output offset:0 atIndex:1];
        const uint8_t *raw = arguments.contents;
        const uint64_t id0 = load_le64(raw);
        const uint64_t id1 = load_le64(raw + 8);
        printf("argument-buffer raw id0=0x%" PRIx64 " id1=0x%" PRIx64 "\n", id0, id1);
        if (id0 != input.gpuAddress || id1 != output.gpuAddress)
            return fail(T3_ENCODE, "encoder wrote wrong GPU addresses (want 0x%" PRIx64 "/0x%" PRIx64 ")",
                        (uint64_t)input.gpuAddress, (uint64_t)output.gpuAddress);

        MTLComputePipelineDescriptor *pipelineDescriptor = [MTLComputePipelineDescriptor new];
        pipelineDescriptor.computeFunction = function;
        pipelineDescriptor.label = @"N48 Metal 3 argument-buffer probe";
        id<MTLComputePipelineState> pipeline =
            [device newComputePipelineStateWithDescriptor:pipelineDescriptor
                                                  options:MTLPipelineOptionNone
                                               reflection:nil
                                                    error:&error];
        if (!pipeline)
            return fail(T3_PIPELINE, "compute pipeline creation failed: %s", metal_error(error).UTF8String);

        id<MTLCommandQueue> queue = [device newCommandQueue];
        if (!queue) return fail(T3_COMMAND, "newCommandQueue returned nil");
        id<MTLCommandBuffer> commandBuffer = [queue commandBuffer];
        id<MTLComputeCommandEncoder> compute = [commandBuffer computeCommandEncoder];
        if (!commandBuffer || !compute) return fail(T3_COMMAND, "command buffer or compute encoder is nil");

        [compute setComputePipelineState:pipeline];
        [compute setBuffer:arguments offset:0 atIndex:0];
        [compute useResource:input usage:MTLResourceUsageRead];
        [compute useResource:output usage:MTLResourceUsageWrite];
        [compute dispatchThreadgroups:MTLSizeMake(1, 1, 1)
                threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [compute endEncoding];
        [commandBuffer commit];
        [commandBuffer waitUntilCompleted];
        if (commandBuffer.status != MTLCommandBufferStatusCompleted || commandBuffer.error)
            return fail(T3_COMMAND, "command buffer failed: status=%lu error=%s",
                        (unsigned long)commandBuffer.status,
                        metal_error(commandBuffer.error).UTF8String);

        const uint32_t *actual = output.contents;
        if (!actual) return fail(T3_READBACK, "output buffer has no CPU mapping");
        int wrong = 0, untouched = 0;
        for (int i = 0; i < COUNT; i++) {
            const uint32_t expected = inputValues[i] ^ xorValue;
            if (actual[i] == sentinel) untouched++;
            if (actual[i] != expected) {
                if (!wrong)
                    fprintf(stderr, "first mismatch at %d: got 0x%08" PRIx32 " expected 0x%08" PRIx32 "\n",
                            i, actual[i], expected);
                wrong++;
            }
        }
        if (wrong)
            return fail(T3_READBACK, "%d/%d argument-buffer compute results are wrong (%d still sentinel)",
                        wrong, COUNT, untouched);

        printf("PASS: Metal 3 argument-buffer XOR compute on %s (%d/%d values)\n",
               device.name.UTF8String ?: "device", COUNT, COUNT);
        return T3_OK;
    }
}
