// Compile twice to keep DXMT's Win32 types separate from the Objective-C SDK.
// The D3D resource owns the Metal texture for the entire synchronous inspection.
#ifdef __OBJC__
#import <Metal/Metal.h>

extern "C" bool inspect_texture(uintptr_t handle, unsigned width, unsigned height, bool *eligible, bool *optimized) {
    @autoreleasepool {
        id<MTLTexture> texture = (id<MTLTexture>)handle;
        if (!texture || texture.width != width || texture.height != height)
            return false;
#if defined(__arm64__) && TARGET_OS_OSX
        *eligible = [texture.device supportsFamily:MTLGPUFamilyApple9];
#else
        *eligible = false;
#endif
        *optimized = texture.allowGPUOptimizedContents;
        return true;
    }
}

#else
#include <dlfcn.h>
#include <thread>
#define main native_smoke_main
#include "d3d11_test.cpp"
#undef main
#include "d3d11_resource.hpp"

extern "C" bool inspect_texture(uintptr_t, unsigned, unsigned, bool *, bool *);

enum class Pattern { Noise, Quantized, Gradient, Blocks, Checker };
enum class Upload { Initial, Update };

struct Test {
    const char *name;
    Pattern pattern;
    UINT width, height;
    UINT padding;
    bool expectOptOut;
    D3D11_USAGE usage = D3D11_USAGE_IMMUTABLE;
    Upload upload = Upload::Initial;
    UINT mipLevels = 1;
    UINT arraySize = 1;
    DXGI_FORMAT format = DXGI_FORMAT_R8G8B8A8_UNORM;
};

static constexpr Test tests[] = {
    {"noise", Pattern::Noise, 1024, 1024, 0, true},
    {"noise-padded", Pattern::Noise, 1024, 1024, 132, true},
    {"noise-quantized", Pattern::Quantized, 1024, 1024, 0, true},
    {"gradient", Pattern::Gradient, 1024, 1024, 0, false},
    {"gradient-padded", Pattern::Gradient, 1024, 1024, 132, false},
    {"blocks", Pattern::Blocks, 1024, 1024, 0, false},
    {"blocks-padded", Pattern::Blocks, 1024, 1024, 132, false},
    {"checker", Pattern::Checker, 1024, 1024, 0, false},
    {"mutable", Pattern::Noise, 1024, 1024, 132, false, D3D11_USAGE_DEFAULT},
    {"narrow", Pattern::Noise, 511, 512, 0, false},
    {"short", Pattern::Noise, 512, 511, 0, false},
    {"minimum", Pattern::Noise, 512, 512, 0, true},
    {"wide", Pattern::Noise, 2049, 512, 0, false},
    {"tall", Pattern::Noise, 512, 2049, 0, false},
    {"mip-chain", Pattern::Noise, 512, 512, 0, false, D3D11_USAGE_IMMUTABLE, Upload::Initial, 2},
    {"array", Pattern::Noise, 512, 512, 0, false, D3D11_USAGE_IMMUTABLE, Upload::Initial, 1, 2},
    {"srgb", Pattern::Noise, 1024, 1024, 0, false, D3D11_USAGE_IMMUTABLE, Upload::Initial,
     1, 1, DXGI_FORMAT_R8G8B8A8_UNORM_SRGB},
    {"update-gradient", Pattern::Gradient, 1024, 1024, 132, false, D3D11_USAGE_DEFAULT, Upload::Update},
    {"update-noise", Pattern::Noise, 1024, 1024, 0, true, D3D11_USAGE_DEFAULT, Upload::Update},
};

static uint32_t pixel(Pattern pattern, UINT x, UINT y, uint32_t &s) {
    s ^= s << 13;
    s ^= s >> 17;
    s ^= s << 5;
    switch (pattern) {
    case Pattern::Noise:
        return s | 0xff000000u;
    case Pattern::Quantized:
        return (s & 0x00c0c0c0u) | 0xff000000u;
    case Pattern::Gradient:
        return 0xff000000u | (x / 4) | ((y / 4) << 8) | (((x + y) / 8) << 16);
    case Pattern::Blocks:
        return 0xff000000u | (((x / 32 + 32 * (y / 32)) * 0x9e3779b9u) & 0xffffffu);
    case Pattern::Checker:
        return (x + y) % 2 ? 0xff000000u : 0xffffffffu;
    }
}

static bool check(Ctx &c, const Test &test, bool candidate) {
    D3D11_TEXTURE2D_DESC desc = {test.width, test.height, test.mipLevels, test.arraySize, test.format,
                                {1, 0}, test.usage, D3D11_BIND_SHADER_RESOURCE, 0, 0};
    UINT count = test.mipLevels * test.arraySize;
    std::vector<std::vector<uint32_t>> buffers(count);
    std::vector<D3D11_SUBRESOURCE_DATA> data(count);
    for (UINT i = 0; i < count; ++i) {
        UINT w = desc.Width >> (i % desc.MipLevels);
        UINT h = desc.Height >> (i % desc.MipLevels);
        UINT stride = w + test.padding / 4;
        buffers[i].resize(stride * h, 0x5a5a5a5au);
        uint32_t seed = 8705 + i;
        for (UINT y = 0; y < h; ++y)
            for (UINT x = 0; x < w; ++x)
                buffers[i][y * stride + x] = pixel(test.pattern, x, y, seed);
        data[i] = {buffers[i].data(), stride * 4, 0};
    }
    Com<ID3D11Texture2D> texture;
    Com<ID3D11ShaderResourceView> srv;
    const auto *initial = test.upload == Upload::Initial ? data.data() : nullptr;
    if (FAILED(c.device->CreateTexture2D(&desc, initial, &texture)))
        return false;
    // Neptune can split initialization into creation followed by a full upload.
    if (test.upload == Upload::Update)
        c.ctx->UpdateSubresource(texture, 0, nullptr, data[0].pSysMem, data[0].SysMemPitch, 0);
    if (FAILED(c.device->CreateShaderResourceView(texture, nullptr, &srv)))
        return false;

    // The staging CopyResource and Map also finish any deferred allocation
    // changes from the immediate context before we inspect the Metal object.
    std::vector<uint32_t> checksums(count);
    for (UINT i = 0; i < count; ++i) {
        UINT w = desc.Width >> (i % desc.MipLevels);
        UINT h = desc.Height >> (i % desc.MipLevels);
        auto bytes = readback_tex2d(c, texture, i, 4);
        if (bytes.size() != w * h * 4)
            return false;
        for (UINT y = 0; y < h; ++y) {
            auto *input = buffers[i].data() + y * (data[i].SysMemPitch / 4);
            if (memcmp(bytes.data() + y * w * 4, input, w * 4) != 0) {
                fprintf(stderr, "%s pixel mismatch in subresource %u row %u\n", test.name, i, y);
                return false;
            }
        }
        checksums[i] = crc32_of(bytes.data(), bytes.size());
    }

    // DXMT's native device texture owns its allocation. Use the pinned source
    // accessors, avoiding layout offsets or interception of allocation calls.
    const auto &resource = dxmt::GetResourceCommon(texture.p)->texture();
    bool eligible, optimized;
    if (!resource || !resource->current() ||
        !inspect_texture(resource->current()->texture().handle, desc.Width, desc.Height, &eligible, &optimized))
        return false;
    bool expected = !(candidate && eligible && test.expectOptOut);
    if (optimized != expected) {
        fprintf(stderr, "%s expected allowGPUOptimizedContents=%d, got %d\n", test.name, expected, optimized);
        return false;
    }
    for (UINT i = 0; i < count; ++i) {
        UINT mip = i % desc.MipLevels;
        printf("%s,%u,%u,%u,%u,%d,%d,%08x\n", test.name, i, desc.Width >> mip, desc.Height >> mip,
               data[i].SysMemPitch, eligible, optimized, checksums[i]);
    }
    return true;
}

int main(int argc, char **argv) {
    if (argc != 2 || (strcmp(argv[1], "baseline") && strcmp(argv[1], "candidate")))
        return 2;
    Dl_info info = {};
    if (!dladdr((void *)D3D11CreateDevice, &info) || !info.dli_fname)
        return 3;
    fprintf(stderr, "DXMT=%s\n", info.dli_fname);
    g_out = stdout;
    Ctx c;
    if (!create_device(c))
        return 4;
    for (const auto &test : tests) {
        if (!check(c, test, !strcmp(argv[1], "candidate"))) {
            fprintf(stderr, "Failed %s\n", test.name);
            return 5;
        }
    }
    return FAILED(c.device->GetDeviceRemovedReason()) ? 6 : 0;
}
#endif
