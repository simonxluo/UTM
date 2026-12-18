// Offscreen macOS D3D11 checks. Reuse DXMT's own test shaders and readback helpers.
#include <dlfcn.h>
#include <thread>
#include <time.h>
#define main native_smoke_main
#include "d3d11_test.cpp"
#undef main

static void require(bool ok, int line) {
    if (!ok) {
        fprintf(stderr, "DXMT draw check failed at line %d\n", line);
        exit(1);
    }
}
#define REQUIRE(condition) require((condition), __LINE__)

static void buffer(Ctx &c, UINT bind, const void *data, UINT size, ID3D11Buffer **out) {
    D3D11_BUFFER_DESC desc = {size, D3D11_USAGE_IMMUTABLE, bind};
    D3D11_SUBRESOURCE_DATA init = {data};
    REQUIRE(SUCCEEDED(c.device->CreateBuffer(&desc, &init, out)));
}

static void check_unbound(ID3D11DeviceContext *ctx) {
    Com<ID3D11InputLayout> layout;
    Com<ID3D11VertexShader> vs;
    Com<ID3D11PixelShader> ps;
    ctx->IAGetInputLayout(&layout);
    ctx->VSGetShader(&vs, nullptr, nullptr);
    ctx->PSGetShader(&ps, nullptr, nullptr);
    REQUIRE(!layout && !vs && !ps);
}

static void check_bindings(Ctx &c) {
    constexpr UINT width = 48, height = 8;
    auto *ctx = c.ctx.p;
    D3D11_TEXTURE2D_DESC td = {width, height, 1, 1, DXGI_FORMAT_R8G8B8A8_UNORM,
                               {1, 0}, D3D11_USAGE_DEFAULT, D3D11_BIND_RENDER_TARGET};
    Com<ID3D11Texture2D> rt;
    Com<ID3D11RenderTargetView> rtv;
    REQUIRE(SUCCEEDED(c.device->CreateTexture2D(&td, nullptr, &rt)));
    REQUIRE(SUCCEEDED(c.device->CreateRenderTargetView(rt, nullptr, &rtv)));

    Com<ID3D11VertexShader> vs;
    Com<ID3D11PixelShader> color, constant;
    REQUIRE(SUCCEEDED(c.device->CreateVertexShader(dxbc_vs_pass, sizeof(dxbc_vs_pass), nullptr, &vs)));
    REQUIRE(SUCCEEDED(c.device->CreatePixelShader(dxbc_ps_color, sizeof(dxbc_ps_color), nullptr, &color)));
    REQUIRE(SUCCEEDED(c.device->CreatePixelShader(dxbc_ps_cbuf, sizeof(dxbc_ps_cbuf), nullptr, &constant)));
    Com<ID3D11Buffer> vb[2], cb;
    Com<ID3D11InputLayout> layout[2];
    const float red[] = {1, 0, 0, 1}, black[] = {0, 0, 0, 1};
    buffer(c, D3D11_BIND_CONSTANT_BUFFER, red, sizeof(red), &cb);
    for (UINT i = 0; i < 2; ++i) {
        Vertex verts[6];
        memcpy(verts, kQuadFull, sizeof(verts));
        for (auto &v : verts) {
            v.color[0] = 0;
            v.color[1] = i == 0;
            v.color[2] = i == 1;
        }
        buffer(c, D3D11_BIND_VERTEX_BUFFER, verts, sizeof(verts), &vb[i]);
        D3D11_INPUT_ELEMENT_DESC elements[3];
        memcpy(elements, kLayout, sizeof(elements));
        for (auto &e : elements)
            e.InputSlot = i * 5;
        REQUIRE(SUCCEEDED(c.device->CreateInputLayout(elements, 3, dxbc_vs_pass, sizeof(dxbc_vs_pass), &layout[i])));
    }
    auto setup = [&] {
        ctx->OMSetRenderTargets(1, &rtv, nullptr);
        ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        UINT stride = sizeof(Vertex), offset = 0;
        for (UINT i = 0; i < 2; ++i)
            ctx->IASetVertexBuffers(i * 5, 1, &vb[i], &stride, &offset);
        ctx->VSSetShader(vs, nullptr, 0);
        ctx->PSSetConstantBuffers(0, 1, &cb);
    };
    auto draw = [&](UINT x, UINT w) {
        D3D11_VIEWPORT viewport = {float(x), 0, float(w), float(height), 0, 1};
        ctx->RSSetViewports(1, &viewport);
        ctx->Draw(6, 0);
    };

    // Use separate stripes so the last draw cannot hide an earlier stale binding.
    ctx->ClearRenderTargetView(rtv, black);
    setup();
    ctx->PSSetShader(color, nullptr, 0);
    ctx->IASetInputLayout(layout[0]);
    draw(0, 8);
    ctx->IASetInputLayout(layout[0]);
    draw(8, 8);
    ctx->PSSetShader(constant, nullptr, 0);
    draw(16, 8);
    ctx->PSSetShader(color, nullptr, 0);
    ctx->IASetInputLayout(layout[1]);
    draw(24, 8);
    ctx->IASetInputLayout(nullptr);
    ctx->VSSetShader(nullptr, nullptr, 0);
    ctx->PSSetShader(nullptr, nullptr, 0);
    check_unbound(ctx);
    ctx->VSSetShader(vs, nullptr, 0);
    ctx->PSSetShader(color, nullptr, 0);
    ctx->IASetInputLayout(layout[0]);
    draw(32, 8);
    ctx->ClearState();
    check_unbound(ctx);
    setup();
    ctx->IASetInputLayout(layout[1]);
    ctx->PSSetShader(color, nullptr, 0);
    draw(40, 8);
    auto image = readback_tex2d(c, rt, 0, 4);
    REQUIRE(image.size() == width * height * 4);
    constexpr int channels[] = {1, 1, 0, 2, 1, 2};
    for (UINT i = 0; i < image.size(); ++i)
        REQUIRE(image[i] == (i % 4 == 3 || i % 4 == channels[i / 4 % width / 8] ? 255 : 0));
    printf("bindings,%08x\n", crc32_of(image.data(), image.size()));

    // With no pixel shader, enabling depth writes can re-enable rasterization.
    // Rebinding the same layout after this change must still allow a depth prepass.
    ctx->ClearState();
    td.Format = DXGI_FORMAT_D32_FLOAT;
    td.BindFlags = D3D11_BIND_DEPTH_STENCIL;
    Com<ID3D11Texture2D> depth;
    Com<ID3D11DepthStencilView> dsv;
    REQUIRE(SUCCEEDED(c.device->CreateTexture2D(&td, nullptr, &depth)));
    REQUIRE(SUCCEEDED(c.device->CreateDepthStencilView(depth, nullptr, &dsv)));
    D3D11_DEPTH_STENCIL_DESC desc = {};
    desc.DepthWriteMask = D3D11_DEPTH_WRITE_MASK_ALL;
    desc.DepthFunc = D3D11_COMPARISON_LESS;
    Com<ID3D11DepthStencilState> off, on;
    REQUIRE(SUCCEEDED(c.device->CreateDepthStencilState(&desc, &off)));
    desc.DepthEnable = TRUE;
    REQUIRE(SUCCEEDED(c.device->CreateDepthStencilState(&desc, &on)));
    ctx->ClearDepthStencilView(dsv, D3D11_CLEAR_DEPTH, 1, 0);
    ctx->ClearRenderTargetView(rtv, black);
    setup();
    ctx->OMSetRenderTargets(0, nullptr, dsv);
    ctx->OMSetDepthStencilState(off, 0);
    ctx->IASetInputLayout(layout[0]);
    draw(0, width / 2);
    ctx->OMSetDepthStencilState(on, 0);
    ctx->IASetInputLayout(layout[0]);
    draw(0, width / 2);
    ctx->OMSetRenderTargets(1, &rtv, dsv);
    ctx->PSSetShader(color, nullptr, 0);
    draw(0, width);
    image = readback_tex2d(c, rt, 0, 4);
    REQUIRE(image.size() == width * height * 4);
    printf("depth,%08x\n", crc32_of(image.data(), image.size()));
    for (UINT y = 0; y < height; ++y)
        for (UINT x = 0; x < width; ++x)
            REQUIRE(px_eq(image, width, x, y, 0, x < width / 2 ? 0 : 255, 0, 255, 0));
    ctx->ClearState();
}

static int mode;
static bool benchmark;
static void workload(Ctx &c, ID3D11DeviceContext *ctx) {
    const unsigned short indices[] = {0, 1, 2, 3, 4, 5};
    Com<ID3D11Buffer> ib, cb[2];
    buffer(c, D3D11_BIND_INDEX_BUFFER, indices, sizeof(indices), &ib);
    ctx->IASetIndexBuffer(ib, DXGI_FORMAT_R16_UINT, 0);
    const float colors[2][4] = {{1, 0, 0, 1}, {0, 1, 0, 1}};
    for (int i = 0; i < 2; ++i)
        buffer(c, D3D11_BIND_CONSTANT_BUFFER, colors[i], sizeof(colors[i]), &cb[i]);
    Com<ID3D11PixelShader> color, constant, texture;
    Com<ID3D11ShaderResourceView> srv[2];
    Com<ID3D11SamplerState> sampler;
    if (mode != 5 && mode != 9)
        ctx->PSSetConstantBuffers(0, 1, &cb[0]);
    if (mode == 5 || mode == 6) {
        REQUIRE(SUCCEEDED(c.device->CreatePixelShader(dxbc_ps_color, sizeof(dxbc_ps_color), nullptr, &color)));
        if (mode == 5)
            ctx->PSSetShader(color, nullptr, 0);
    }
    if (mode >= 6 && mode <= 8)
        ctx->PSGetShader(&constant, nullptr, nullptr);
    if (mode >= 7) {
        REQUIRE(SUCCEEDED(c.device->CreatePixelShader(dxbc_ps_tex, sizeof(dxbc_ps_tex), nullptr, &texture)));
        const uint8_t texels[2][4] = {{0, 0, 255, 255}, {255, 255, 0, 255}};
        D3D11_TEXTURE2D_DESC td = {1, 1, 1, 1, DXGI_FORMAT_R8G8B8A8_UNORM,
                                   {1, 0}, D3D11_USAGE_IMMUTABLE, D3D11_BIND_SHADER_RESOURCE};
        for (int i = 0; i < 2; ++i) {
            D3D11_SUBRESOURCE_DATA init = {texels[i], 4, 0};
            Com<ID3D11Texture2D> tex;
            REQUIRE(SUCCEEDED(c.device->CreateTexture2D(&td, &init, &tex)));
            REQUIRE(SUCCEEDED(c.device->CreateShaderResourceView(tex, nullptr, &srv[i])));
        }
        D3D11_SAMPLER_DESC sd = {};
        sd.Filter = D3D11_FILTER_MIN_MAG_MIP_POINT;
        sd.AddressU = sd.AddressV = sd.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
        sd.ComparisonFunc = D3D11_COMPARISON_NEVER;
        sd.MaxAnisotropy = 1;
        REQUIRE(SUCCEEDED(c.device->CreateSamplerState(&sd, &sampler)));
        ctx->PSSetSamplers(0, 1, &sampler);
        if (mode == 9)
            ctx->PSSetShader(texture, nullptr, 0);
    }

    auto switch_binding = [&](int i) {
        if (mode == 6) {
            ctx->PSSetShader((i & 1) ? constant.p : color.p, nullptr, 0);
        } else if (mode == 9) {
            ctx->PSSetShaderResources(0, 1, &srv[i & 1]);
        } else {
            if (mode == 8) {
                ID3D11Buffer *no_buffer = nullptr;
                ID3D11ShaderResourceView *no_view = nullptr;
                ID3D11SamplerState *no_sampler = nullptr;
                ctx->PSSetShader(nullptr, nullptr, 0);
                ctx->PSSetConstantBuffers(0, 1, &no_buffer);
                ctx->PSSetShaderResources(0, 1, &no_view);
                ctx->PSSetSamplers(0, 1, &no_sampler);
            }
            int slot = (i >> 1) & 1;
            if (i & 1) {
                ctx->PSSetShader(texture, nullptr, 0);
                ctx->PSSetShaderResources(0, 1, &srv[slot]);
                if (mode == 8)
                    ctx->PSSetSamplers(0, 1, &sampler);
            } else {
                ctx->PSSetShader(constant, nullptr, 0);
                ctx->PSSetConstantBuffers(0, 1, &cb[slot]);
            }
        }
    };
    D3D11_QUERY_DESC qd = {D3D11_QUERY_EVENT, 0};
    Com<ID3D11Query> query;
    REQUIRE(SUCCEEDED(c.device->CreateQuery(&qd, &query)));
    Com<ID3D11InputLayout> original;
    ctx->IAGetInputLayout(&original);
    REQUIRE(original.p != nullptr);

    int count = benchmark ? 2048 : 4;
    for (int round = 0; round < (benchmark ? 39 : 1); ++round) {
        auto start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        auto cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
        for (int i = 0; i < count; ++i) {
            if (mode >= 6)
                switch_binding(i);
            else if (mode == 4)
                ctx->IASetInputLayout(original);
            else if (mode == 2)
                ctx->PSSetConstantBuffers(0, 1, &cb[i & 1]);
            else if (mode == 3) {
                D3D11_VIEWPORT vp = {0, 0, float(15 + (i & 1)), 16, 0, 1};
                ctx->RSSetViewports(1, &vp);
            }
            if (mode == 0)
                ctx->Draw(6, 0);
            else
                ctx->DrawIndexed(6, 0, 0);
        }
        cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu;
        auto sent = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        ctx->End(query);
        ctx->Flush();
        for (;;) {
            BOOL complete = FALSE;
            HRESULT hr = ctx->GetData(query, &complete, sizeof(complete), D3D11_ASYNC_GETDATA_DONOTFLUSH);
            REQUIRE(SUCCEEDED(hr) && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - sent < 3000000000ull);
            if (hr == S_OK && complete)
                break;
            std::this_thread::yield();
        }
        auto finished = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (round >= 7)
            printf("time,%d,%.3f,%.3f,%.3f\n", mode, double(sent-start)/count, double(finished-start)/count, double(cpu)/count);
    }
    // Keep the fourth stripe from the final timed draw. Replay the other three
    // outside the timer. The fixture's extra draw repeats only stripe three.
    if (mode >= 6) {
        for (int i = 0; i < 3; ++i) {
            D3D11_VIEWPORT vp = {float(i * 4), 0, 4, 16, 0, 1};
            ctx->RSSetViewports(1, &vp);
            switch_binding(i);
            if (mode == 8) {
                Com<ID3D11Buffer> bound_cb;
                Com<ID3D11ShaderResourceView> bound_view;
                Com<ID3D11SamplerState> bound_sampler;
                ctx->PSGetConstantBuffers(0, 1, &bound_cb);
                ctx->PSGetShaderResources(0, 1, &bound_view);
                ctx->PSGetSamplers(0, 1, &bound_sampler);
                REQUIRE(bound_cb.p == ((i & 1) ? nullptr : cb[i >> 1].p));
                REQUIRE(bound_view.p == ((i & 1) ? srv[i >> 1].p : nullptr));
                REQUIRE(bound_sampler.p == ((i & 1) ? sampler.p : nullptr));
            }
            ctx->DrawIndexed(6, 0, 0);
        }
    }
}

int main(int argc, char **argv) {
    benchmark = argc == 2 && strcmp(argv[1], "--benchmark") == 0;
    REQUIRE(argc == 1 || benchmark);
    Dl_info lib = {};
    REQUIRE(dladdr((void *)D3D11CreateDevice, &lib) && lib.dli_fname);
    fprintf(stderr, "DXMT=%s\n", lib.dli_fname);
    g_out = stdout;
    Ctx c;
    REQUIRE(create_device(c));
    check_bindings(c);
    for (mode = 0; mode < 10; ++mode) {
        auto img = draw_and_read(c, 16, 16, kQuadFull, 6, dxbc_vs_pass, sizeof(dxbc_vs_pass),
                                 dxbc_ps_cbuf, sizeof(dxbc_ps_cbuf), DXGI_FORMAT_R8G8B8A8_UNORM, workload);
        REQUIRE(img.size() == 16 * 16 * 4);
        printf("image,%d,%08x\n", mode, crc32_of(img.data(), img.size()));
    }
    REQUIRE(SUCCEEDED(c.device->GetDeviceRemovedReason()));
}
