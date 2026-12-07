#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <d3d12.h>
#include <d3dcompiler.h>
#include <dxgi1_6.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#pragma comment(lib, "d3d12.lib")
#pragma comment(lib, "dxgi.lib")
#pragma comment(lib, "d3dcompiler.lib")
#pragma comment(lib, "user32.lib")

static const UINT kVirtioVendor = 0x1af4;
static const UINT kVirtioDevice = 0x1050;

template<typename T>
static void release(T *&p)
{
    if (p) { p->Release(); p = nullptr; }
}

static void print_hr(const char *label, HRESULT hr)
{
    std::printf("%s: 0x%08lx\n", label, static_cast<unsigned long>(hr));
}

static D3D12_HEAP_PROPERTIES make_heap_props(D3D12_HEAP_TYPE type)
{
    D3D12_HEAP_PROPERTIES hp{};
    hp.Type = type;
    hp.CreationNodeMask = 1;
    hp.VisibleNodeMask = 1;
    return hp;
}

static D3D12_RESOURCE_DESC make_buf_desc(UINT64 size, D3D12_RESOURCE_FLAGS flags = D3D12_RESOURCE_FLAG_NONE)
{
    D3D12_RESOURCE_DESC d{};
    d.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
    d.Width = size;
    d.Height = 1;
    d.DepthOrArraySize = 1;
    d.MipLevels = 1;
    d.Format = DXGI_FORMAT_UNKNOWN;
    d.SampleDesc.Count = 1;
    d.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
    d.Flags = flags;
    return d;
}

static D3D12_RESOURCE_BARRIER make_barrier(ID3D12Resource *res, D3D12_RESOURCE_STATES before, D3D12_RESOURCE_STATES after)
{
    D3D12_RESOURCE_BARRIER b{};
    b.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
    b.Transition.pResource = res;
    b.Transition.Subresource = D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;
    b.Transition.StateBefore = before;
    b.Transition.StateAfter = after;
    return b;
}

static bool wait_fence(ID3D12CommandQueue *q, ID3D12Fence *f, HANDLE ev, UINT64 &val, DWORD timeout_ms = 15000)
{
    ++val;
    HRESULT hr = q->Signal(f, val);
    if (FAILED(hr)) { print_hr("Queue::Signal", hr); return false; }
    if (f->GetCompletedValue() < val) {
        hr = f->SetEventOnCompletion(val, ev);
        if (FAILED(hr)) { print_hr("Fence::SetEventOnCompletion", hr); return false; }
        DWORD w = WaitForSingleObject(ev, timeout_ms);
        if (w != WAIT_OBJECT_0) {
            std::printf("Fence wait timeout/fail w=0x%lx completed=%llu target=%llu\n",
                        static_cast<unsigned long>(w),
                        static_cast<unsigned long long>(f->GetCompletedValue()),
                        static_cast<unsigned long long>(val));
            return false;
        }
    }
    return true;
}

static HRESULT compile_hlsl(const char *src, const char *entry, const char *target, ID3DBlob **blob)
{
    ID3DBlob *err = nullptr;
    HRESULT hr = D3DCompile(src, std::strlen(src), "phase3-stress.hlsl",
                            nullptr, nullptr, entry, target,
                            D3DCOMPILE_ENABLE_STRICTNESS, 0, blob, &err);
    if (FAILED(hr) && err) {
        std::printf("D3DCompile(%s/%s): %.*s\n", entry, target,
                    static_cast<int>(err->GetBufferSize()),
                    static_cast<const char *>(err->GetBufferPointer()));
    }
    release(err);
    return hr;
}

static LRESULT CALLBACK wnd_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == WM_DESTROY) { PostQuitMessage(0); return 0; }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

static HWND create_window(UINT w, UINT h, const char *title)
{
    HINSTANCE inst = GetModuleHandleA(nullptr);
    const char *cls = "VdxPhase3StressWnd";
    WNDCLASSA wc{};
    wc.hInstance = inst;
    wc.lpfnWndProc = wnd_proc;
    wc.lpszClassName = cls;
    wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
    if (!RegisterClassA(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS)
        return nullptr;
    HWND hwnd = CreateWindowExA(0, cls, title, WS_OVERLAPPEDWINDOW,
                                CW_USEDEFAULT, CW_USEDEFAULT, static_cast<int>(w), static_cast<int>(h),
                                nullptr, nullptr, inst, nullptr);
    if (hwnd) { ShowWindow(hwnd, SW_SHOW); UpdateWindow(hwnd); }
    return hwnd;
}

static void pump_messages()
{
    MSG msg{};
    while (PeekMessageA(&msg, nullptr, 0, 0, PM_REMOVE)) {
        TranslateMessage(&msg);
        DispatchMessageA(&msg);
    }
}

// 1) Staging pressure > 9 GiB cumulative (144 x 64 MiB = 9216 MiB) with sliding window
//    of 32 live unmapped heaps (2 GiB resident at once) to stress hostmem BAR CPU-window trimming.
static bool run_staging_pressure(ID3D12Device *dev, ID3D12CommandQueue *q,
                                 ID3D12CommandAllocator *alloc, ID3D12GraphicsCommandList *list,
                                 ID3D12Fence *fence, HANDLE ev, UINT64 &fval)
{
    const UINT64 kChunkBytes = 64ull * 1024ull * 1024ull; // 64 MiB
    const UINT kTotalChunks = 144;                        // 9.0 GiB cumulative
    const UINT kLiveWindow = 24;                          // 1.5 GiB live simultaneously
    const UINT64 kVerifyBytes = 4096;                     // check first & last 4 KiB per chunk

    D3D12_HEAP_PROPERTIES hp_up = make_heap_props(D3D12_HEAP_TYPE_UPLOAD);
    D3D12_HEAP_PROPERTIES hp_def = make_heap_props(D3D12_HEAP_TYPE_DEFAULT);
    D3D12_HEAP_PROPERTIES hp_rb = make_heap_props(D3D12_HEAP_TYPE_READBACK);
    D3D12_RESOURCE_DESC chunk_desc = make_buf_desc(kChunkBytes);
    D3D12_RESOURCE_DESC verify_desc = make_buf_desc(kVerifyBytes * 2);

    ID3D12Resource *gpu_buf = nullptr;
    ID3D12Resource *rb_buf = nullptr;
    std::vector<ID3D12Resource *> live_ring(kLiveWindow, nullptr);
    bool ok = false;

    HRESULT hr = dev->CreateCommittedResource(&hp_def, D3D12_HEAP_FLAG_NONE, &verify_desc,
                                              D3D12_RESOURCE_STATE_COPY_DEST, nullptr, IID_PPV_ARGS(&gpu_buf));
    if (FAILED(hr)) { print_hr("staging: CreateCommittedResource(DEFAULT)", hr); goto done; }
    hr = dev->CreateCommittedResource(&hp_rb, D3D12_HEAP_FLAG_NONE, &verify_desc,
                                      D3D12_RESOURCE_STATE_COPY_DEST, nullptr, IID_PPV_ARGS(&rb_buf));
    if (FAILED(hr)) { print_hr("staging: CreateCommittedResource(READBACK)", hr); goto done; }

    for (UINT i = 0; i < kTotalChunks; ++i) {
        UINT slot = i % kLiveWindow;
        release(live_ring[slot]);

        ID3D12Resource *up = nullptr;
        hr = dev->CreateCommittedResource(&hp_up, D3D12_HEAP_FLAG_NONE, &chunk_desc,
                                          D3D12_RESOURCE_STATE_GENERIC_READ, nullptr, IID_PPV_ARGS(&up));
        if (FAILED(hr)) {
            std::printf("staging: CreateCommittedResource(UPLOAD 64MiB) failed at iter=%u hr=0x%08lx\n",
                        i, static_cast<unsigned long>(hr));
            goto done;
        }
        live_ring[slot] = up;

        void *mapped = nullptr;
        D3D12_RANGE zero{0, 0};
        hr = up->Map(0, &zero, &mapped);
        if (FAILED(hr)) {
            std::printf("staging: Map failed at iter=%u hr=0x%08lx\n", i, static_cast<unsigned long>(hr));
            goto done;
        }
        uint32_t *head = static_cast<uint32_t *>(mapped);
        uint32_t *tail = reinterpret_cast<uint32_t *>(static_cast<uint8_t *>(mapped) + kChunkBytes - kVerifyBytes);
        uint32_t tag = 0xA0000000u | (i << 12);
        for (UINT k = 0; k < kVerifyBytes / 4; ++k) {
            head[k] = tag | k;
            tail[k] = (tag ^ 0x55550000u) | k;
        }
        up->Unmap(0, nullptr);

        // Verify every 8th chunk on GPU + READBACK, plus first and last chunk
        if (i == 0 || i == kTotalChunks - 1 || (i % 8) == 0) {
            hr = alloc->Reset();
            if (FAILED(hr)) goto done;
            hr = list->Reset(alloc, nullptr);
            if (FAILED(hr)) goto done;
            list->CopyBufferRegion(gpu_buf, 0, up, 0, kVerifyBytes);
            list->CopyBufferRegion(gpu_buf, kVerifyBytes, up, kChunkBytes - kVerifyBytes, kVerifyBytes);
            D3D12_RESOURCE_BARRIER b1 = make_barrier(gpu_buf, D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_COPY_SOURCE);
            list->ResourceBarrier(1, &b1);
            list->CopyBufferRegion(rb_buf, 0, gpu_buf, 0, kVerifyBytes * 2);
            D3D12_RESOURCE_BARRIER b2 = make_barrier(gpu_buf, D3D12_RESOURCE_STATE_COPY_SOURCE, D3D12_RESOURCE_STATE_COPY_DEST);
            list->ResourceBarrier(1, &b2);
            hr = list->Close();
            if (FAILED(hr)) goto done;

            ID3D12CommandList *lists[] = { list };
            q->ExecuteCommandLists(1, lists);
            if (!wait_fence(q, fence, ev, fval)) goto done;

            void *rb_map = nullptr;
            D3D12_RANGE rr{0, static_cast<SIZE_T>(kVerifyBytes * 2)};
            hr = rb_buf->Map(0, &rr, &rb_map);
            if (FAILED(hr)) goto done;
            const uint32_t *r0 = static_cast<const uint32_t *>(rb_map);
            const uint32_t *r1 = r0 + (kVerifyBytes / 4);
            for (UINT k = 0; k < kVerifyBytes / 4; ++k) {
                if (r0[k] != (tag | k) || r1[k] != ((tag ^ 0x55550000u) | k)) {
                    std::printf("staging: data mismatch iter=%u k=%u got=(0x%08x,0x%08x)\n", i, k, r0[k], r1[k]);
                    rb_buf->Unmap(0, &zero);
                    goto done;
                }
            }
            rb_buf->Unmap(0, &zero);
        }
    }

    std::printf("STRESS[staging]: PASS total_mib=%llu live_window_mib=%llu\n",
                static_cast<unsigned long long>((kTotalChunks * kChunkBytes) / (1024 * 1024)),
                static_cast<unsigned long long>((kLiveWindow * kChunkBytes) / (1024 * 1024)));
    ok = true;

done:
    for (auto *&p : live_ring) release(p);
    release(rb_buf);
    release(gpu_buf);
    if (!ok) std::printf("STRESS[staging]: FAIL\n");
    return ok;
}

// 2) Multi-queue cross-ring causal ordering: COPY -> COMPUTE -> DIRECT with cross-queue fences x20
static bool run_multiqueue(ID3D12Device *dev, ID3D12CommandQueue *direct_q,
                           ID3D12CommandAllocator *direct_alloc, ID3D12GraphicsCommandList *direct_list,
                           ID3D12Fence *direct_fence, HANDLE ev, UINT64 &direct_fval)
{
    static const char *kCsSrc =
        "RWStructuredBuffer<uint> buf : register(u0);\n"
        "[numthreads(64, 1, 1)]\n"
        "void main(uint3 tid : SV_DispatchThreadID) {\n"
        "    buf[tid.x] = (buf[tid.x] ^ 0xCAFEBABEu) + tid.x * 7u;\n"
        "}\n";

    const UINT kCount = 64;
    const UINT64 kBytes = kCount * sizeof(uint32_t);
    const UINT kIters = 20;

    ID3D12CommandQueue *copy_q = nullptr, *comp_q = nullptr;
    ID3D12CommandAllocator *copy_alloc = nullptr, *comp_alloc = nullptr;
    ID3D12GraphicsCommandList *copy_list = nullptr, *comp_list = nullptr;
    ID3D12Fence *f_copy = nullptr, *f_comp = nullptr;
    ID3DBlob *cs_blob = nullptr, *rs_blob = nullptr, *rs_err = nullptr;
    ID3D12RootSignature *rs = nullptr;
    ID3D12PipelineState *pso = nullptr;
    ID3D12Resource *up = nullptr, *gpu = nullptr, *rb = nullptr;
    bool ok = false;

    D3D12_COMMAND_QUEUE_DESC cqd{}; cqd.Type = D3D12_COMMAND_LIST_TYPE_COPY;
    D3D12_COMMAND_QUEUE_DESC qqd{}; qqd.Type = D3D12_COMMAND_LIST_TYPE_COMPUTE;

    HRESULT hr = dev->CreateCommandQueue(&cqd, IID_PPV_ARGS(&copy_q));
    if (FAILED(hr)) { print_hr("multiqueue: CreateCommandQueue(COPY)", hr); goto done; }
    hr = dev->CreateCommandQueue(&qqd, IID_PPV_ARGS(&comp_q));
    if (FAILED(hr)) { print_hr("multiqueue: CreateCommandQueue(COMPUTE)", hr); goto done; }

    hr = dev->CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_COPY, IID_PPV_ARGS(&copy_alloc));
    if (FAILED(hr)) goto done;
    hr = dev->CreateCommandList(0, D3D12_COMMAND_LIST_TYPE_COPY, copy_alloc, nullptr, IID_PPV_ARGS(&copy_list));
    if (FAILED(hr)) goto done;
    copy_list->Close();

    hr = dev->CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_COMPUTE, IID_PPV_ARGS(&comp_alloc));
    if (FAILED(hr)) goto done;
    hr = dev->CreateCommandList(0, D3D12_COMMAND_LIST_TYPE_COMPUTE, comp_alloc, nullptr, IID_PPV_ARGS(&comp_list));
    if (FAILED(hr)) goto done;
    comp_list->Close();

    hr = dev->CreateFence(0, D3D12_FENCE_FLAG_NONE, IID_PPV_ARGS(&f_copy));
    if (FAILED(hr)) goto done;
    hr = dev->CreateFence(0, D3D12_FENCE_FLAG_NONE, IID_PPV_ARGS(&f_comp));
    if (FAILED(hr)) goto done;

    hr = compile_hlsl(kCsSrc, "main", "cs_5_0", &cs_blob);
    if (FAILED(hr)) goto done;
    {
        D3D12_ROOT_PARAMETER p{};
        p.ParameterType = D3D12_ROOT_PARAMETER_TYPE_UAV;
        p.Descriptor.ShaderRegister = 0;
        p.ShaderVisibility = D3D12_SHADER_VISIBILITY_ALL;
        D3D12_ROOT_SIGNATURE_DESC rsd{}; rsd.NumParameters = 1; rsd.pParameters = &p;
        hr = D3D12SerializeRootSignature(&rsd, D3D_ROOT_SIGNATURE_VERSION_1, &rs_blob, &rs_err);
        if (FAILED(hr)) goto done;
        hr = dev->CreateRootSignature(0, rs_blob->GetBufferPointer(), rs_blob->GetBufferSize(), IID_PPV_ARGS(&rs));
        if (FAILED(hr)) goto done;
        D3D12_COMPUTE_PIPELINE_STATE_DESC pd{};
        pd.pRootSignature = rs;
        pd.CS = { cs_blob->GetBufferPointer(), cs_blob->GetBufferSize() };
        hr = dev->CreateComputePipelineState(&pd, IID_PPV_ARGS(&pso));
        if (FAILED(hr)) goto done;
    }

    {
        D3D12_HEAP_PROPERTIES hp_up = make_heap_props(D3D12_HEAP_TYPE_UPLOAD);
        D3D12_HEAP_PROPERTIES hp_def = make_heap_props(D3D12_HEAP_TYPE_DEFAULT);
        D3D12_HEAP_PROPERTIES hp_rb = make_heap_props(D3D12_HEAP_TYPE_READBACK);
        D3D12_RESOURCE_DESC bd = make_buf_desc(kBytes);
        D3D12_RESOURCE_DESC uavd = make_buf_desc(kBytes, D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS);
        hr = dev->CreateCommittedResource(&hp_up, D3D12_HEAP_FLAG_NONE, &bd, D3D12_RESOURCE_STATE_GENERIC_READ, nullptr, IID_PPV_ARGS(&up));
        if (FAILED(hr)) goto done;
        hr = dev->CreateCommittedResource(&hp_def, D3D12_HEAP_FLAG_NONE, &uavd, D3D12_RESOURCE_STATE_COMMON, nullptr, IID_PPV_ARGS(&gpu));
        if (FAILED(hr)) goto done;
        hr = dev->CreateCommittedResource(&hp_rb, D3D12_HEAP_FLAG_NONE, &bd, D3D12_RESOURCE_STATE_COPY_DEST, nullptr, IID_PPV_ARGS(&rb));
        if (FAILED(hr)) goto done;
    }

    for (UINT iter = 1; iter <= kIters; ++iter) {
        void *m = nullptr;
        D3D12_RANGE z{0, 0};
        hr = up->Map(0, &z, &m);
        if (FAILED(hr)) goto done;
        uint32_t *u = static_cast<uint32_t *>(m);
        for (UINT k = 0; k < kCount; ++k) u[k] = (iter << 16) | k;
        up->Unmap(0, nullptr);

        // COPY queue: upload -> gpu (COMMON decays automatically on copy queue)
        hr = copy_alloc->Reset(); if (FAILED(hr)) goto done;
        hr = copy_list->Reset(copy_alloc, nullptr); if (FAILED(hr)) goto done;
        copy_list->CopyBufferRegion(gpu, 0, up, 0, kBytes);
        hr = copy_list->Close(); if (FAILED(hr)) goto done;
        {
            ID3D12CommandList *cl[] = { copy_list };
            copy_q->ExecuteCommandLists(1, cl);
        }
        hr = copy_q->Signal(f_copy, iter); if (FAILED(hr)) goto done;

        // COMPUTE queue: wait f_copy -> dispatch UAV -> signal f_comp
        hr = comp_q->Wait(f_copy, iter); if (FAILED(hr)) goto done;
        hr = comp_alloc->Reset(); if (FAILED(hr)) goto done;
        hr = comp_list->Reset(comp_alloc, pso); if (FAILED(hr)) goto done;
        comp_list->SetComputeRootSignature(rs);
        comp_list->SetComputeRootUnorderedAccessView(0, gpu->GetGPUVirtualAddress());
        comp_list->Dispatch(1, 1, 1);
        hr = comp_list->Close(); if (FAILED(hr)) goto done;
        {
            ID3D12CommandList *cl[] = { comp_list };
            comp_q->ExecuteCommandLists(1, cl);
        }
        hr = comp_q->Signal(f_comp, iter); if (FAILED(hr)) goto done;

        // DIRECT queue: wait f_comp -> copy gpu -> rb -> signal direct_fence
        hr = direct_q->Wait(f_comp, iter); if (FAILED(hr)) goto done;
        hr = direct_alloc->Reset(); if (FAILED(hr)) goto done;
        hr = direct_list->Reset(direct_alloc, nullptr); if (FAILED(hr)) goto done;
        D3D12_RESOURCE_BARRIER b1 = make_barrier(gpu, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_COPY_SOURCE);
        direct_list->ResourceBarrier(1, &b1);
        direct_list->CopyBufferRegion(rb, 0, gpu, 0, kBytes);
        D3D12_RESOURCE_BARRIER b2 = make_barrier(gpu, D3D12_RESOURCE_STATE_COPY_SOURCE, D3D12_RESOURCE_STATE_COMMON);
        direct_list->ResourceBarrier(1, &b2);
        hr = direct_list->Close(); if (FAILED(hr)) goto done;
        {
            ID3D12CommandList *cl[] = { direct_list };
            direct_q->ExecuteCommandLists(1, cl);
        }
        if (!wait_fence(direct_q, direct_fence, ev, direct_fval)) goto done;

        D3D12_RANGE rr{0, static_cast<SIZE_T>(kBytes)};
        hr = rb->Map(0, &rr, &m); if (FAILED(hr)) goto done;
        const uint32_t *r = static_cast<const uint32_t *>(m);
        for (UINT k = 0; k < kCount; ++k) {
            uint32_t orig = (iter << 16) | k;
            uint32_t expected = (orig ^ 0xCAFEBABEu) + k * 7u;
            if (r[k] != expected) {
                std::printf("multiqueue: mismatch iter=%u k=%u got=0x%08x expected=0x%08x\n", iter, k, r[k], expected);
                rb->Unmap(0, &z);
                goto done;
            }
        }
        rb->Unmap(0, &z);
    }

    std::printf("STRESS[multiqueue]: PASS iters=%u\n", kIters);
    ok = true;

done:
    release(rb); release(gpu); release(up);
    release(pso); release(rs); release(rs_err); release(rs_blob); release(cs_blob);
    release(f_comp); release(f_copy);
    release(comp_list); release(comp_alloc); release(copy_list); release(copy_alloc);
    release(comp_q); release(copy_q);
    if (!ok) std::printf("STRESS[multiqueue]: FAIL\n");
    return ok;
}

// 3) Cold PSO batch: create 64 distinct graphics PSOs back-to-back, then draw with all 64
static bool run_pso_batch(ID3D12Device *dev, ID3D12CommandQueue *q,
                          ID3D12CommandAllocator *alloc, ID3D12GraphicsCommandList *list,
                          ID3D12Fence *fence, HANDLE ev, UINT64 &fval)
{
    const UINT kNumPsos = 64;
    static const char *kVsSrc =
        "struct VSOut { float4 pos : SV_POSITION; };\n"
        "VSOut main(uint id : SV_VertexID) {\n"
        "    float2 p[3] = { float2(0,0.5), float2(0.5,-0.5), float2(-0.5,-0.5) };\n"
        "    VSOut o; o.pos = float4(p[id], 0, 1); return o;\n"
        "}\n";

    ID3DBlob *vs_blob = nullptr, *rs_blob = nullptr, *rs_err = nullptr;
    ID3D12RootSignature *rs = nullptr;
    ID3D12Resource *rt = nullptr;
    ID3D12DescriptorHeap *rtv_heap = nullptr;
    std::vector<ID3D12PipelineState *> psos(kNumPsos, nullptr);
    bool ok = false;

    HRESULT hr = compile_hlsl(kVsSrc, "main", "vs_5_0", &vs_blob);
    if (FAILED(hr)) goto done;

    {
        D3D12_ROOT_SIGNATURE_DESC rsd{};
        hr = D3D12SerializeRootSignature(&rsd, D3D_ROOT_SIGNATURE_VERSION_1, &rs_blob, &rs_err);
        if (FAILED(hr)) goto done;
        hr = dev->CreateRootSignature(0, rs_blob->GetBufferPointer(), rs_blob->GetBufferSize(), IID_PPV_ARGS(&rs));
        if (FAILED(hr)) goto done;
    }

    LARGE_INTEGER freq{}, t0{}, t1{};
    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&t0);

    for (UINT i = 0; i < kNumPsos; ++i) {
        char ps_src[256];
        std::snprintf(ps_src, sizeof(ps_src),
                      "float4 main() : SV_TARGET { return float4(%f, %f, %f, 1.0); }\n",
                      (i % 8) / 8.0f, ((i / 8) % 8) / 8.0f, 0.5f);
        ID3DBlob *ps_blob = nullptr;
        hr = compile_hlsl(ps_src, "main", "ps_5_0", &ps_blob);
        if (FAILED(hr)) goto done;

        D3D12_GRAPHICS_PIPELINE_STATE_DESC pd{};
        pd.pRootSignature = rs;
        pd.VS = { vs_blob->GetBufferPointer(), vs_blob->GetBufferSize() };
        pd.PS = { ps_blob->GetBufferPointer(), ps_blob->GetBufferSize() };
        pd.BlendState.RenderTarget[0].RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL;
        pd.BlendState.RenderTarget[0].BlendEnable = (i & 1) ? TRUE : FALSE;
        pd.BlendState.RenderTarget[0].SrcBlend = D3D12_BLEND_ONE;
        pd.BlendState.RenderTarget[0].DestBlend = D3D12_BLEND_ZERO;
        pd.BlendState.RenderTarget[0].BlendOp = D3D12_BLEND_OP_ADD;
        pd.BlendState.RenderTarget[0].SrcBlendAlpha = D3D12_BLEND_ONE;
        pd.BlendState.RenderTarget[0].DestBlendAlpha = D3D12_BLEND_ZERO;
        pd.BlendState.RenderTarget[0].BlendOpAlpha = D3D12_BLEND_OP_ADD;
        pd.SampleMask = UINT_MAX;
        pd.RasterizerState.FillMode = D3D12_FILL_MODE_SOLID;
        pd.RasterizerState.CullMode = (i & 2) ? D3D12_CULL_MODE_BACK : D3D12_CULL_MODE_NONE;
        pd.PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
        pd.NumRenderTargets = 1;
        pd.RTVFormats[0] = DXGI_FORMAT_B8G8R8A8_UNORM;
        pd.SampleDesc.Count = 1;

        hr = dev->CreateGraphicsPipelineState(&pd, IID_PPV_ARGS(&psos[i]));
        release(ps_blob);
        if (FAILED(hr)) {
            std::printf("pso_batch: CreateGraphicsPipelineState[%u] failed hr=0x%08lx\n",
                        i, static_cast<unsigned long>(hr));
            goto done;
        }
    }

    {
        D3D12_RESOURCE_DESC rtd{};
        rtd.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
        rtd.Width = 64; rtd.Height = 64; rtd.DepthOrArraySize = 1; rtd.MipLevels = 1;
        rtd.Format = DXGI_FORMAT_B8G8R8A8_UNORM; rtd.SampleDesc.Count = 1;
        rtd.Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;
        D3D12_HEAP_PROPERTIES hp = make_heap_props(D3D12_HEAP_TYPE_DEFAULT);
        hr = dev->CreateCommittedResource(&hp, D3D12_HEAP_FLAG_NONE, &rtd,
                                          D3D12_RESOURCE_STATE_RENDER_TARGET, nullptr, IID_PPV_ARGS(&rt));
        if (FAILED(hr)) goto done;

        D3D12_DESCRIPTOR_HEAP_DESC hd{}; hd.NumDescriptors = 1; hd.Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV;
        hr = dev->CreateDescriptorHeap(&hd, IID_PPV_ARGS(&rtv_heap));
        if (FAILED(hr)) goto done;
        dev->CreateRenderTargetView(rt, nullptr, rtv_heap->GetCPUDescriptorHandleForHeapStart());
    }

    hr = alloc->Reset(); if (FAILED(hr)) goto done;
    hr = list->Reset(alloc, psos[0]); if (FAILED(hr)) goto done;
    {
        D3D12_CPU_DESCRIPTOR_HANDLE rtv = rtv_heap->GetCPUDescriptorHandleForHeapStart();
        D3D12_VIEWPORT vp{0, 0, 64, 64, 0, 1};
        D3D12_RECT sc{0, 0, 64, 64};
        list->RSSetViewports(1, &vp);
        list->RSSetScissorRects(1, &sc);
        list->OMSetRenderTargets(1, &rtv, FALSE, nullptr);
        list->SetGraphicsRootSignature(rs);
        list->IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        for (UINT i = 0; i < kNumPsos; ++i) {
            list->SetPipelineState(psos[i]);
            list->DrawInstanced(3, 1, 0, 0);
        }
    }
    hr = list->Close(); if (FAILED(hr)) goto done;
    {
        ID3D12CommandList *cl[] = { list };
        q->ExecuteCommandLists(1, cl);
    }
    if (!wait_fence(q, fence, ev, fval, 30000)) goto done;

    QueryPerformanceCounter(&t1);
    double ms = 1000.0 * static_cast<double>(t1.QuadPart - t0.QuadPart) / static_cast<double>(freq.QuadPart);
    std::printf("STRESS[pso_batch]: PASS count=%u elapsed_ms=%.1f\n", kNumPsos, ms);
    ok = true;

done:
    for (auto *&p : psos) release(p);
    release(rtv_heap); release(rt);
    release(rs); release(rs_err); release(rs_blob); release(vs_blob);
    if (!ok) std::printf("STRESS[pso_batch]: FAIL\n");
    return ok;
}

// 4) Rapid ResizeBuffers stress across 20 size changes (including odd resolution 513x377)
static bool run_resize_stress(ID3D12Device *dev, ID3D12CommandQueue *q,
                              ID3D12CommandAllocator *alloc, ID3D12GraphicsCommandList *list,
                              ID3D12Fence *fence, HANDLE ev, UINT64 &fval,
                              IDXGIFactory4 *factory, bool abrupt_kill)
{
    static const UINT kSizes[][2] = {
        {640, 480}, {800, 600}, {320, 240}, {1024, 768}, {513, 377}
    };
    const UINT kResizes = abrupt_kill ? 2 : 20;

    HWND hwnd = create_window(640, 480, abrupt_kill ? "vDx Abrupt Kill Test" : "vDx Resize Stress");
    if (!hwnd) { std::printf("STRESS[resize]: FAIL CreateWindow\n"); return false; }

    IDXGISwapChain1 *sc1 = nullptr;
    IDXGISwapChain3 *sc3 = nullptr;
    ID3D12DescriptorHeap *rtv_heap = nullptr;
    ID3D12Resource *bufs[2] = {nullptr, nullptr};
    bool ok = false;

    DXGI_SWAP_CHAIN_DESC1 scd{};
    scd.Width = 640; scd.Height = 480;
    scd.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    scd.BufferCount = 2;
    scd.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    scd.SampleDesc.Count = 1;
    scd.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;

    HRESULT hr = factory->CreateSwapChainForHwnd(q, hwnd, &scd, nullptr, nullptr, &sc1);
    if (FAILED(hr)) { print_hr("resize: CreateSwapChainForHwnd", hr); goto done; }
    hr = sc1->QueryInterface(IID_PPV_ARGS(&sc3));
    if (FAILED(hr)) goto done;

    {
        D3D12_DESCRIPTOR_HEAP_DESC hd{}; hd.NumDescriptors = 2; hd.Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV;
        hr = dev->CreateDescriptorHeap(&hd, IID_PPV_ARGS(&rtv_heap));
        if (FAILED(hr)) goto done;
    }

    UINT inc = dev->GetDescriptorHandleIncrementSize(D3D12_DESCRIPTOR_HEAP_TYPE_RTV);
    for (UINT r = 0; r < kResizes; ++r) {
        UINT w = kSizes[r % 5][0];
        UINT h = kSizes[r % 5][1];
        if (r > 0) {
            if (!wait_fence(q, fence, ev, fval)) goto done;
            release(bufs[0]); release(bufs[1]);
            hr = sc3->ResizeBuffers(2, w, h, DXGI_FORMAT_B8G8R8A8_UNORM, 0);
            if (FAILED(hr)) {
                std::printf("resize: ResizeBuffers(%ux%u) iter=%u failed hr=0x%08lx\n",
                            w, h, r, static_cast<unsigned long>(hr));
                goto done;
            }
        }
        D3D12_CPU_DESCRIPTOR_HANDLE base = rtv_heap->GetCPUDescriptorHandleForHeapStart();
        for (UINT b = 0; b < 2; ++b) {
            release(bufs[b]);
            hr = sc3->GetBuffer(b, IID_PPV_ARGS(&bufs[b]));
            if (FAILED(hr)) goto done;
            D3D12_CPU_DESCRIPTOR_HANDLE hdl{ base.ptr + static_cast<SIZE_T>(b) * inc };
            dev->CreateRenderTargetView(bufs[b], nullptr, hdl);
        }

        for (UINT f = 0; f < 4; ++f) {
            pump_messages();
            UINT idx = sc3->GetCurrentBackBufferIndex();
            hr = alloc->Reset(); if (FAILED(hr)) goto done;
            hr = list->Reset(alloc, nullptr); if (FAILED(hr)) goto done;
            D3D12_RESOURCE_BARRIER b1 = make_barrier(bufs[idx], D3D12_RESOURCE_STATE_PRESENT, D3D12_RESOURCE_STATE_RENDER_TARGET);
            list->ResourceBarrier(1, &b1);
            D3D12_CPU_DESCRIPTOR_HANDLE hdl{ base.ptr + static_cast<SIZE_T>(idx) * inc };
            float col[4] = { 0.1f * (r % 5), 0.25f * f, 0.6f, 1.0f };
            list->ClearRenderTargetView(hdl, col, 0, nullptr);
            D3D12_RESOURCE_BARRIER b2 = make_barrier(bufs[idx], D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_PRESENT);
            list->ResourceBarrier(1, &b2);
            hr = list->Close(); if (FAILED(hr)) goto done;
            ID3D12CommandList *cl[] = { list };
            q->ExecuteCommandLists(1, cl);
            hr = sc3->Present(0, 0);
            if (FAILED(hr)) { print_hr("resize: Present", hr); goto done; }

            if (abrupt_kill && r == 1 && f == 2) {
                std::printf("STRESS[abrupt_kill]: PASS terminating mid-flight\n");
                std::fflush(stdout);
                TerminateProcess(GetCurrentProcess(), 0);
            }
            if (!wait_fence(q, fence, ev, fval)) goto done;
        }
    }

    std::printf("STRESS[resize]: PASS resizes=%u\n", kResizes);
    ok = true;

done:
    wait_fence(q, fence, ev, fval);
    release(bufs[0]); release(bufs[1]);
    release(rtv_heap); release(sc3); release(sc1);
    DestroyWindow(hwnd);
    if (!ok) std::printf("STRESS[resize]: FAIL\n");
    return ok;
}

int main(int argc, char **argv)
{
    bool do_staging = false, do_mq = false, do_pso = false, do_resize = false, do_kill = false;
    if (argc <= 1) {
        do_staging = do_mq = do_pso = do_resize = true;
    } else {
        for (int i = 1; i < argc; ++i) {
            if (std::strcmp(argv[i], "--all") == 0) { do_staging = do_mq = do_pso = do_resize = true; }
            else if (std::strcmp(argv[i], "--staging") == 0) do_staging = true;
            else if (std::strcmp(argv[i], "--multiqueue") == 0) do_mq = true;
            else if (std::strcmp(argv[i], "--pso-batch") == 0) do_pso = true;
            else if (std::strcmp(argv[i], "--resize-stress") == 0) do_resize = true;
            else if (std::strcmp(argv[i], "--abrupt-kill") == 0) do_kill = true;
        }
    }

    IDXGIFactory4 *factory = nullptr;
    HRESULT hr = CreateDXGIFactory2(0, IID_PPV_ARGS(&factory));
    if (FAILED(hr)) { print_hr("CreateDXGIFactory2", hr); return 1; }

    IDXGIAdapter1 *adapter = nullptr;
    for (UINT i = 0; ; ++i) {
        IDXGIAdapter1 *a = nullptr;
        if (factory->EnumAdapters1(i, &a) == DXGI_ERROR_NOT_FOUND) break;
        DXGI_ADAPTER_DESC1 d{}; a->GetDesc1(&d);
        if (d.VendorId == kVirtioVendor && d.DeviceId == kVirtioDevice) { adapter = a; break; }
        release(a);
    }
    if (!adapter) { std::printf("VirtIO adapter not found\n"); release(factory); return 2; }

    ID3D12Device *dev = nullptr;
    hr = D3D12CreateDevice(adapter, D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&dev));
    if (FAILED(hr)) { print_hr("D3D12CreateDevice", hr); release(adapter); release(factory); return 3; }

    ID3D12CommandQueue *q = nullptr;
    ID3D12CommandAllocator *alloc = nullptr;
    ID3D12GraphicsCommandList *list = nullptr;
    ID3D12Fence *fence = nullptr;
    HANDLE ev = CreateEventA(nullptr, FALSE, FALSE, nullptr);
    UINT64 fval = 0;
    bool ok = true;

    D3D12_COMMAND_QUEUE_DESC qd{}; qd.Type = D3D12_COMMAND_LIST_TYPE_DIRECT;
    hr = dev->CreateCommandQueue(&qd, IID_PPV_ARGS(&q));
    if (FAILED(hr)) { ok = false; goto cleanup; }
    hr = dev->CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_DIRECT, IID_PPV_ARGS(&alloc));
    if (FAILED(hr)) { ok = false; goto cleanup; }
    hr = dev->CreateCommandList(0, D3D12_COMMAND_LIST_TYPE_DIRECT, alloc, nullptr, IID_PPV_ARGS(&list));
    if (FAILED(hr)) { ok = false; goto cleanup; }
    list->Close();
    hr = dev->CreateFence(0, D3D12_FENCE_FLAG_NONE, IID_PPV_ARGS(&fence));
    if (FAILED(hr) || !ev) { ok = false; goto cleanup; }

    if (ok && do_staging) ok = run_staging_pressure(dev, q, alloc, list, fence, ev, fval);
    if (ok && do_mq)      ok = run_multiqueue(dev, q, alloc, list, fence, ev, fval);
    if (ok && do_pso)     ok = run_pso_batch(dev, q, alloc, list, fence, ev, fval);
    if (ok && do_resize)  ok = run_resize_stress(dev, q, alloc, list, fence, ev, fval, factory, false);
    if (ok && do_kill)    ok = run_resize_stress(dev, q, alloc, list, fence, ev, fval, factory, true);

cleanup:
    if (ev) CloseHandle(ev);
    release(fence); release(list); release(alloc); release(q);
    release(dev); release(adapter); release(factory);

    std::printf("RESULT: %s\n", ok ? "PASS" : "FAIL");
    return ok ? 0 : 4;
}
