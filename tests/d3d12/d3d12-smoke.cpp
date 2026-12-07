#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <d3d12.h>
#include <d3dcompiler.h>
#include <dxgi1_6.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#pragma comment(lib, "d3d12.lib")
#pragma comment(lib, "dxgi.lib")
#pragma comment(lib, "d3dcompiler.lib")
#pragma comment(lib, "user32.lib")

static const UINT kVirtioVendor = 0x1af4;
static const UINT kVirtioDevice = 0x1050;

static const char *hr_name(HRESULT hr)
{
    switch (hr) {
    case S_OK: return "S_OK";
    case DXGI_ERROR_NOT_FOUND: return "DXGI_ERROR_NOT_FOUND";
    case DXGI_ERROR_UNSUPPORTED: return "DXGI_ERROR_UNSUPPORTED";
    case DXGI_ERROR_DEVICE_REMOVED: return "DXGI_ERROR_DEVICE_REMOVED";
    case DXGI_ERROR_DEVICE_RESET: return "DXGI_ERROR_DEVICE_RESET";
    case DXGI_ERROR_INVALID_CALL: return "DXGI_ERROR_INVALID_CALL";
    case E_INVALIDARG: return "E_INVALIDARG";
    case E_OUTOFMEMORY: return "E_OUTOFMEMORY";
    case E_NOTIMPL: return "E_NOTIMPL";
    case E_FAIL: return "E_FAIL";
    default: return "HRESULT";
    }
}

static void print_hr(const char *label, HRESULT hr)
{
    std::printf("%s: 0x%08lx (%s)\n", label,
                static_cast<unsigned long>(hr), hr_name(hr));
}

template<typename T>
static void release(T *&obj)
{
    if (obj) {
        obj->Release();
        obj = nullptr;
    }
}

static LRESULT CALLBACK wnd_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == WM_DESTROY) {
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

static HWND create_window(UINT width, UINT height)
{
    HINSTANCE inst = GetModuleHandleA(nullptr);
    const char *cls = "VdxD3D12SmokeWindow";
    WNDCLASSA wc{};
    wc.hInstance = inst;
    wc.lpfnWndProc = wnd_proc;
    wc.lpszClassName = cls;
    wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
    if (!RegisterClassA(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS)
        return nullptr;

    RECT rc{0, 0, static_cast<LONG>(width), static_cast<LONG>(height)};
    AdjustWindowRect(&rc, WS_OVERLAPPEDWINDOW, FALSE);
    HWND hwnd = CreateWindowExA(0, cls, "vDx D3D12 Smoke",
                                WS_OVERLAPPEDWINDOW,
                                CW_USEDEFAULT, CW_USEDEFAULT,
                                rc.right - rc.left, rc.bottom - rc.top,
                                nullptr, nullptr, inst, nullptr);
    if (hwnd) {
        ShowWindow(hwnd, SW_SHOW);
        UpdateWindow(hwnd);
    }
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

static D3D12_HEAP_PROPERTIES make_heap_props(D3D12_HEAP_TYPE type)
{
    D3D12_HEAP_PROPERTIES hp{};
    hp.Type = type;
    hp.CPUPageProperty = D3D12_CPU_PAGE_PROPERTY_UNKNOWN;
    hp.MemoryPoolPreference = D3D12_MEMORY_POOL_UNKNOWN;
    hp.CreationNodeMask = 1;
    hp.VisibleNodeMask = 1;
    return hp;
}

static D3D12_RESOURCE_DESC make_buffer_desc(UINT64 size, D3D12_RESOURCE_FLAGS flags = D3D12_RESOURCE_FLAG_NONE)
{
    D3D12_RESOURCE_DESC d{};
    d.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
    d.Alignment = 0;
    d.Width = size;
    d.Height = 1;
    d.DepthOrArraySize = 1;
    d.MipLevels = 1;
    d.Format = DXGI_FORMAT_UNKNOWN;
    d.SampleDesc.Count = 1;
    d.SampleDesc.Quality = 0;
    d.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
    d.Flags = flags;
    return d;
}

static D3D12_RESOURCE_BARRIER make_transition(ID3D12Resource *res,
                                              D3D12_RESOURCE_STATES before,
                                              D3D12_RESOURCE_STATES after)
{
    D3D12_RESOURCE_BARRIER b{};
    b.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
    b.Flags = D3D12_RESOURCE_BARRIER_FLAG_NONE;
    b.Transition.pResource = res;
    b.Transition.Subresource = D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;
    b.Transition.StateBefore = before;
    b.Transition.StateAfter = after;
    return b;
}

static bool wait_for_fence(ID3D12CommandQueue *queue, ID3D12Fence *fence,
                           HANDLE event_handle, UINT64 &fence_val,
                           DWORD timeout_ms, double *elapsed_ms_out = nullptr)
{
    ++fence_val;
    LARGE_INTEGER freq{}, t0{}, t1{};
    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&t0);

    HRESULT hr = queue->Signal(fence, fence_val);
    if (FAILED(hr)) {
        print_hr("CommandQueue::Signal", hr);
        return false;
    }

    if (fence->GetCompletedValue() < fence_val) {
        hr = fence->SetEventOnCompletion(fence_val, event_handle);
        if (FAILED(hr)) {
            print_hr("Fence::SetEventOnCompletion", hr);
            return false;
        }
        DWORD w = WaitForSingleObject(event_handle, timeout_ms);
        if (w != WAIT_OBJECT_0) {
            std::printf("Fence wait failed: wait=0x%lx completed=%llu target=%llu\n",
                        static_cast<unsigned long>(w),
                        static_cast<unsigned long long>(fence->GetCompletedValue()),
                        static_cast<unsigned long long>(fence_val));
            return false;
        }
    }

    QueryPerformanceCounter(&t1);
    if (elapsed_ms_out)
        *elapsed_ms_out = 1000.0 * static_cast<double>(t1.QuadPart - t0.QuadPart) / static_cast<double>(freq.QuadPart);
    return true;
}

static HRESULT compile_hlsl(const char *src, const char *entry, const char *target, ID3DBlob **blob)
{
    ID3DBlob *err = nullptr;
    HRESULT hr = D3DCompile(src, std::strlen(src), "d3d12-smoke.hlsl",
                            nullptr, nullptr, entry, target,
                            D3DCOMPILE_ENABLE_STRICTNESS, 0, blob, &err);
    if (FAILED(hr) && err) {
        std::printf("D3DCompile(%s/%s) error: %.*s\n", entry, target,
                    static_cast<int>(err->GetBufferSize()),
                    static_cast<const char *>(err->GetBufferPointer()));
    }
    release(err);
    return hr;
}

static void dump_features(ID3D12Device *device)
{
    D3D_FEATURE_LEVEL levels[] = {
        D3D_FEATURE_LEVEL_12_2,
        D3D_FEATURE_LEVEL_12_1,
        D3D_FEATURE_LEVEL_12_0,
        D3D_FEATURE_LEVEL_11_1,
        D3D_FEATURE_LEVEL_11_0,
    };
    D3D12_FEATURE_DATA_FEATURE_LEVELS fl{};
    fl.NumFeatureLevels = static_cast<UINT>(sizeof(levels) / sizeof(levels[0]));
    fl.pFeatureLevelsRequested = levels;
    if (SUCCEEDED(device->CheckFeatureSupport(D3D12_FEATURE_FEATURE_LEVELS, &fl, sizeof(fl)))) {
        std::printf("FEATURE_LEVEL: 0x%x\n", static_cast<unsigned>(fl.MaxSupportedFeatureLevel));
    }

    D3D12_FEATURE_DATA_SHADER_MODEL sm{};
    sm.HighestShaderModel = D3D_SHADER_MODEL_6_7;
    if (SUCCEEDED(device->CheckFeatureSupport(D3D12_FEATURE_SHADER_MODEL, &sm, sizeof(sm)))) {
        std::printf("SHADER_MODEL: 0x%x\n", static_cast<unsigned>(sm.HighestShaderModel));
    } else {
        sm.HighestShaderModel = D3D_SHADER_MODEL_5_1;
        if (SUCCEEDED(device->CheckFeatureSupport(D3D12_FEATURE_SHADER_MODEL, &sm, sizeof(sm)))) {
            std::printf("SHADER_MODEL: 0x%x\n", static_cast<unsigned>(sm.HighestShaderModel));
        }
    }

    D3D12_FEATURE_DATA_D3D12_OPTIONS opt{};
    if (SUCCEEDED(device->CheckFeatureSupport(D3D12_FEATURE_D3D12_OPTIONS, &opt, sizeof(opt)))) {
        std::printf("RESOURCE_BINDING_TIER: %d\n", static_cast<int>(opt.ResourceBindingTier));
        std::printf("RESOURCE_HEAP_TIER: %d\n", static_cast<int>(opt.ResourceHeapTier));
        std::printf("TILED_RESOURCES_TIER: %d\n", static_cast<int>(opt.TiledResourcesTier));
        std::printf("CONSERVATIVE_RAST_TIER: %d\n", static_cast<int>(opt.ConservativeRasterizationTier));
    }

    D3D12_FEATURE_DATA_D3D12_OPTIONS5 opt5{};
    if (SUCCEEDED(device->CheckFeatureSupport(D3D12_FEATURE_D3D12_OPTIONS5, &opt5, sizeof(opt5)))) {
        std::printf("RENDER_PASS_TIER: %d\n", static_cast<int>(opt5.RenderPassesTier));
        std::printf("RAYTRACING_TIER: %d\n", static_cast<int>(opt5.RaytracingTier));
    }

    D3D12_FEATURE_DATA_ARCHITECTURE1 arch{};
    if (SUCCEEDED(device->CheckFeatureSupport(D3D12_FEATURE_ARCHITECTURE1, &arch, sizeof(arch)))) {
        std::printf("ARCH_UMA: %d ARCH_TBDR: %d\n", arch.UMA ? 1 : 0, arch.TileBasedRenderer ? 1 : 0);
    }
}

static bool test_upload_readback(ID3D12Device *device, ID3D12CommandQueue *queue,
                                 ID3D12CommandAllocator *alloc, ID3D12GraphicsCommandList *list,
                                 ID3D12Fence *fence, HANDLE fence_ev, UINT64 &fence_val)
{
    const UINT kCount = 256;
    const UINT64 kBytes = kCount * sizeof(uint32_t);
    D3D12_RESOURCE_DESC desc = make_buffer_desc(kBytes);

    ID3D12Resource *upload = nullptr;
    ID3D12Resource *gpu = nullptr;
    ID3D12Resource *readback = nullptr;
    bool ok = false;

    D3D12_HEAP_PROPERTIES hp_up = make_heap_props(D3D12_HEAP_TYPE_UPLOAD);
    D3D12_HEAP_PROPERTIES hp_def = make_heap_props(D3D12_HEAP_TYPE_DEFAULT);
    D3D12_HEAP_PROPERTIES hp_rb = make_heap_props(D3D12_HEAP_TYPE_READBACK);

    HRESULT hr = device->CreateCommittedResource(&hp_up, D3D12_HEAP_FLAG_NONE, &desc,
                                                 D3D12_RESOURCE_STATE_GENERIC_READ, nullptr,
                                                 IID_PPV_ARGS(&upload));
    if (FAILED(hr)) { print_hr("CreateCommittedResource(UPLOAD)", hr); goto done; }

    hr = device->CreateCommittedResource(&hp_def, D3D12_HEAP_FLAG_NONE, &desc,
                                         D3D12_RESOURCE_STATE_COPY_DEST, nullptr,
                                         IID_PPV_ARGS(&gpu));
    if (FAILED(hr)) { print_hr("CreateCommittedResource(DEFAULT)", hr); goto done; }

    hr = device->CreateCommittedResource(&hp_rb, D3D12_HEAP_FLAG_NONE, &desc,
                                         D3D12_RESOURCE_STATE_COPY_DEST, nullptr,
                                         IID_PPV_ARGS(&readback));
    if (FAILED(hr)) { print_hr("CreateCommittedResource(READBACK)", hr); goto done; }

    {
        void *mapped = nullptr;
        D3D12_RANGE empty_range{0, 0};
        hr = upload->Map(0, &empty_range, &mapped);
        if (FAILED(hr)) { print_hr("UPLOAD::Map", hr); goto done; }
        uint32_t *u = static_cast<uint32_t *>(mapped);
        for (UINT i = 0; i < kCount; ++i)
            u[i] = 0x5A000000u ^ (i * 0x010101u);
        upload->Unmap(0, nullptr);
    }

    hr = alloc->Reset();
    if (FAILED(hr)) { print_hr("CommandAllocator::Reset", hr); goto done; }
    hr = list->Reset(alloc, nullptr);
    if (FAILED(hr)) { print_hr("CommandList::Reset", hr); goto done; }

    list->CopyBufferRegion(gpu, 0, upload, 0, kBytes);
    {
        D3D12_RESOURCE_BARRIER b = make_transition(gpu, D3D12_RESOURCE_STATE_COPY_DEST,
                                                   D3D12_RESOURCE_STATE_COPY_SOURCE);
        list->ResourceBarrier(1, &b);
    }
    list->CopyBufferRegion(readback, 0, gpu, 0, kBytes);

    hr = list->Close();
    if (FAILED(hr)) { print_hr("CommandList::Close", hr); goto done; }

    {
        ID3D12CommandList *lists[] = { list };
        queue->ExecuteCommandLists(1, lists);
    }

    double elapsed_ms = 0.0;
    if (!wait_for_fence(queue, fence, fence_ev, fence_val, 5000, &elapsed_ms))
        goto done;

    {
        void *mapped = nullptr;
        D3D12_RANGE read_range{0, static_cast<SIZE_T>(kBytes)};
        hr = readback->Map(0, &read_range, &mapped);
        if (FAILED(hr)) { print_hr("READBACK::Map", hr); goto done; }
        const uint32_t *r = static_cast<const uint32_t *>(mapped);
        UINT mismatches = 0;
        for (UINT i = 0; i < kCount; ++i) {
            uint32_t expected = 0x5A000000u ^ (i * 0x010101u);
            if (r[i] != expected) {
                if (mismatches < 4) {
                    std::printf("upload_readback mismatch[%u]: got=0x%08x expected=0x%08x\n",
                                i, r[i], expected);
                }
                ++mismatches;
            }
        }
        D3D12_RANGE zero_range{0, 0};
        readback->Unmap(0, &zero_range);
        if (mismatches == 0) {
            std::printf("STAGE[upload_readback]: PASS fence_ms=%.2f\n", elapsed_ms);
            ok = true;
        } else {
            std::printf("STAGE[upload_readback]: FAIL mismatches=%u\n", mismatches);
        }
    }

done:
    release(readback);
    release(gpu);
    release(upload);
    if (!ok)
        std::printf("STAGE[upload_readback]: FAIL\n");
    return ok;
}

static bool test_rtv_clear_readback(ID3D12Device *device, ID3D12CommandQueue *queue,
                                    ID3D12CommandAllocator *alloc, ID3D12GraphicsCommandList *list,
                                    ID3D12Fence *fence, HANDLE fence_ev, UINT64 &fence_val)
{
    const UINT kW = 64;
    const UINT kH = 64;
    const UINT kRowPitch = 256; // D3D12_TEXTURE_DATA_PITCH_ALIGNMENT
    const UINT64 kReadbackBytes = static_cast<UINT64>(kRowPitch) * kH;

    ID3D12Resource *rt = nullptr;
    ID3D12Resource *rb = nullptr;
    ID3D12DescriptorHeap *rtv_heap = nullptr;
    bool ok = false;

    D3D12_RESOURCE_DESC rt_desc{};
    rt_desc.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
    rt_desc.Width = kW;
    rt_desc.Height = kH;
    rt_desc.DepthOrArraySize = 1;
    rt_desc.MipLevels = 1;
    rt_desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    rt_desc.SampleDesc.Count = 1;
    rt_desc.Layout = D3D12_TEXTURE_LAYOUT_UNKNOWN;
    rt_desc.Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;

    D3D12_CLEAR_VALUE clear_val{};
    clear_val.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    clear_val.Color[0] = 0.25f;
    clear_val.Color[1] = 0.50f;
    clear_val.Color[2] = 0.75f;
    clear_val.Color[3] = 1.00f;

    D3D12_HEAP_PROPERTIES hp_def = make_heap_props(D3D12_HEAP_TYPE_DEFAULT);
    D3D12_HEAP_PROPERTIES hp_rb = make_heap_props(D3D12_HEAP_TYPE_READBACK);
    D3D12_RESOURCE_DESC rb_desc = make_buffer_desc(kReadbackBytes);

    HRESULT hr = device->CreateCommittedResource(&hp_def, D3D12_HEAP_FLAG_NONE, &rt_desc,
                                                 D3D12_RESOURCE_STATE_RENDER_TARGET, &clear_val,
                                                 IID_PPV_ARGS(&rt));
    if (FAILED(hr)) { print_hr("CreateCommittedResource(RT)", hr); goto done; }

    hr = device->CreateCommittedResource(&hp_rb, D3D12_HEAP_FLAG_NONE, &rb_desc,
                                         D3D12_RESOURCE_STATE_COPY_DEST, nullptr,
                                         IID_PPV_ARGS(&rb));
    if (FAILED(hr)) { print_hr("CreateCommittedResource(RT_RB)", hr); goto done; }

    {
        D3D12_DESCRIPTOR_HEAP_DESC hd{};
        hd.NumDescriptors = 1;
        hd.Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV;
        hr = device->CreateDescriptorHeap(&hd, IID_PPV_ARGS(&rtv_heap));
        if (FAILED(hr)) { print_hr("CreateDescriptorHeap(RTV)", hr); goto done; }
    }

    D3D12_CPU_DESCRIPTOR_HANDLE rtv = rtv_heap->GetCPUDescriptorHandleForHeapStart();
    device->CreateRenderTargetView(rt, nullptr, rtv);

    hr = alloc->Reset();
    if (FAILED(hr)) { print_hr("CommandAllocator::Reset(RT)", hr); goto done; }
    hr = list->Reset(alloc, nullptr);
    if (FAILED(hr)) { print_hr("CommandList::Reset(RT)", hr); goto done; }

    list->ClearRenderTargetView(rtv, clear_val.Color, 0, nullptr);
    {
        D3D12_RESOURCE_BARRIER b = make_transition(rt, D3D12_RESOURCE_STATE_RENDER_TARGET,
                                                   D3D12_RESOURCE_STATE_COPY_SOURCE);
        list->ResourceBarrier(1, &b);
    }

    {
        D3D12_TEXTURE_COPY_LOCATION dst{};
        dst.pResource = rb;
        dst.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT;
        dst.PlacedFootprint.Offset = 0;
        dst.PlacedFootprint.Footprint.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        dst.PlacedFootprint.Footprint.Width = kW;
        dst.PlacedFootprint.Footprint.Height = kH;
        dst.PlacedFootprint.Footprint.Depth = 1;
        dst.PlacedFootprint.Footprint.RowPitch = kRowPitch;

        D3D12_TEXTURE_COPY_LOCATION src{};
        src.pResource = rt;
        src.Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX;
        src.SubresourceIndex = 0;

        list->CopyTextureRegion(&dst, 0, 0, 0, &src, nullptr);
    }

    hr = list->Close();
    if (FAILED(hr)) { print_hr("CommandList::Close(RT)", hr); goto done; }

    {
        ID3D12CommandList *lists[] = { list };
        queue->ExecuteCommandLists(1, lists);
    }

    if (!wait_for_fence(queue, fence, fence_ev, fence_val, 5000))
        goto done;

    {
        void *mapped = nullptr;
        D3D12_RANGE rr{0, static_cast<SIZE_T>(kReadbackBytes)};
        hr = rb->Map(0, &rr, &mapped);
        if (FAILED(hr)) { print_hr("RT_RB::Map", hr); goto done; }
        const uint8_t *px = static_cast<const uint8_t *>(mapped);
        // BGRA expected: B=191 (0.75*255), G=128 (0.5*255), R=64 (0.25*255), A=255
        int b = px[0], g = px[1], r = px[2], a = px[3];
        D3D12_RANGE zr{0, 0};
        rb->Unmap(0, &zr);
        if (std::abs(b - 191) <= 2 && std::abs(g - 128) <= 2 &&
            std::abs(r - 64) <= 2 && a == 255) {
            std::printf("STAGE[rtv_clear_readback]: PASS bgra=(%d,%d,%d,%d)\n", b, g, r, a);
            ok = true;
        } else {
            std::printf("STAGE[rtv_clear_readback]: FAIL bgra=(%d,%d,%d,%d) expected=(191,128,64,255)\n",
                        b, g, r, a);
        }
    }

done:
    release(rtv_heap);
    release(rb);
    release(rt);
    if (!ok)
        std::printf("STAGE[rtv_clear_readback]: FAIL\n");
    return ok;
}

static bool test_compute_uav(ID3D12Device *device, ID3D12CommandQueue *queue,
                             ID3D12CommandAllocator *alloc, ID3D12GraphicsCommandList *list,
                             ID3D12Fence *fence, HANDLE fence_ev, UINT64 &fence_val)
{
    static const char *kCsSrc =
        "RWStructuredBuffer<uint> outBuf : register(u0);\n"
        "[numthreads(64, 1, 1)]\n"
        "void main(uint3 tid : SV_DispatchThreadID) {\n"
        "    outBuf[tid.x] = tid.x * 0x10101u + 0x123456u;\n"
        "}\n";

    const UINT kCount = 64;
    const UINT64 kBytes = kCount * sizeof(uint32_t);

    ID3DBlob *cs_blob = nullptr;
    ID3DBlob *rs_blob = nullptr;
    ID3DBlob *rs_err = nullptr;
    ID3D12RootSignature *rs = nullptr;
    ID3D12PipelineState *pso = nullptr;
    ID3D12Resource *uav_buf = nullptr;
    ID3D12Resource *rb_buf = nullptr;
    bool ok = false;

    HRESULT hr = compile_hlsl(kCsSrc, "main", "cs_5_0", &cs_blob);
    if (FAILED(hr)) goto done;

    {
        D3D12_ROOT_PARAMETER param{};
        param.ParameterType = D3D12_ROOT_PARAMETER_TYPE_UAV;
        param.Descriptor.ShaderRegister = 0;
        param.Descriptor.RegisterSpace = 0;
        param.ShaderVisibility = D3D12_SHADER_VISIBILITY_ALL;

        D3D12_ROOT_SIGNATURE_DESC rsd{};
        rsd.NumParameters = 1;
        rsd.pParameters = &param;
        rsd.Flags = D3D12_ROOT_SIGNATURE_FLAG_NONE;
        hr = D3D12SerializeRootSignature(&rsd, D3D_ROOT_SIGNATURE_VERSION_1, &rs_blob, &rs_err);
        if (FAILED(hr)) { print_hr("D3D12SerializeRootSignature(CS)", hr); goto done; }

        hr = device->CreateRootSignature(0, rs_blob->GetBufferPointer(), rs_blob->GetBufferSize(),
                                         IID_PPV_ARGS(&rs));
        if (FAILED(hr)) { print_hr("CreateRootSignature(CS)", hr); goto done; }
    }

    {
        D3D12_COMPUTE_PIPELINE_STATE_DESC pd{};
        pd.pRootSignature = rs;
        pd.CS.pShaderBytecode = cs_blob->GetBufferPointer();
        pd.CS.BytecodeLength = cs_blob->GetBufferSize();
        hr = device->CreateComputePipelineState(&pd, IID_PPV_ARGS(&pso));
        if (FAILED(hr)) { print_hr("CreateComputePipelineState", hr); goto done; }
    }

    {
        D3D12_HEAP_PROPERTIES hp_def = make_heap_props(D3D12_HEAP_TYPE_DEFAULT);
        D3D12_HEAP_PROPERTIES hp_rb = make_heap_props(D3D12_HEAP_TYPE_READBACK);
        D3D12_RESOURCE_DESC uav_desc = make_buffer_desc(kBytes, D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS);
        D3D12_RESOURCE_DESC rb_desc = make_buffer_desc(kBytes);

        hr = device->CreateCommittedResource(&hp_def, D3D12_HEAP_FLAG_NONE, &uav_desc,
                                             D3D12_RESOURCE_STATE_UNORDERED_ACCESS, nullptr,
                                             IID_PPV_ARGS(&uav_buf));
        if (FAILED(hr)) { print_hr("CreateCommittedResource(UAV)", hr); goto done; }

        hr = device->CreateCommittedResource(&hp_rb, D3D12_HEAP_FLAG_NONE, &rb_desc,
                                             D3D12_RESOURCE_STATE_COPY_DEST, nullptr,
                                             IID_PPV_ARGS(&rb_buf));
        if (FAILED(hr)) { print_hr("CreateCommittedResource(CS_RB)", hr); goto done; }
    }

    hr = alloc->Reset();
    if (FAILED(hr)) { print_hr("CommandAllocator::Reset(CS)", hr); goto done; }
    hr = list->Reset(alloc, pso);
    if (FAILED(hr)) { print_hr("CommandList::Reset(CS)", hr); goto done; }

    list->SetComputeRootSignature(rs);
    list->SetComputeRootUnorderedAccessView(0, uav_buf->GetGPUVirtualAddress());
    list->Dispatch(1, 1, 1);

    {
        D3D12_RESOURCE_BARRIER b = make_transition(uav_buf, D3D12_RESOURCE_STATE_UNORDERED_ACCESS,
                                                   D3D12_RESOURCE_STATE_COPY_SOURCE);
        list->ResourceBarrier(1, &b);
    }
    list->CopyBufferRegion(rb_buf, 0, uav_buf, 0, kBytes);

    hr = list->Close();
    if (FAILED(hr)) { print_hr("CommandList::Close(CS)", hr); goto done; }

    {
        ID3D12CommandList *lists[] = { list };
        queue->ExecuteCommandLists(1, lists);
    }

    if (!wait_for_fence(queue, fence, fence_ev, fence_val, 5000))
        goto done;

    {
        void *mapped = nullptr;
        D3D12_RANGE rr{0, static_cast<SIZE_T>(kBytes)};
        hr = rb_buf->Map(0, &rr, &mapped);
        if (FAILED(hr)) { print_hr("CS_RB::Map", hr); goto done; }
        const uint32_t *r = static_cast<const uint32_t *>(mapped);
        UINT mismatches = 0;
        for (UINT i = 0; i < kCount; ++i) {
            uint32_t expected = i * 0x10101u + 0x123456u;
            if (r[i] != expected) {
                if (mismatches < 4) {
                    std::printf("compute_uav mismatch[%u]: got=0x%08x expected=0x%08x\n",
                                i, r[i], expected);
                }
                ++mismatches;
            }
        }
        D3D12_RANGE zr{0, 0};
        rb_buf->Unmap(0, &zr);
        if (mismatches == 0) {
            std::printf("STAGE[compute_uav]: PASS\n");
            ok = true;
        } else {
            std::printf("STAGE[compute_uav]: FAIL mismatches=%u\n", mismatches);
        }
    }

done:
    release(rb_buf);
    release(uav_buf);
    release(pso);
    release(rs);
    release(rs_err);
    release(rs_blob);
    release(cs_blob);
    if (!ok)
        std::printf("STAGE[compute_uav]: FAIL\n");
    return ok;
}

static bool test_present(ID3D12Device *device, ID3D12CommandQueue *queue,
                         ID3D12CommandAllocator *alloc, ID3D12GraphicsCommandList *list,
                         ID3D12Fence *fence, HANDLE fence_ev, UINT64 &fence_val,
                         IDXGIFactory4 *factory, UINT frames)
{
    static const char *kVsPsSrc =
        "struct VSOut { float4 pos : SV_POSITION; float4 col : COLOR; };\n"
        "VSOut vs_main(uint id : SV_VertexID) {\n"
        "    float2 p[3] = { float2(0.0, 0.6), float2(0.6, -0.6), float2(-0.6, -0.6) };\n"
        "    float4 c[3] = { float4(1,0.2,0.2,1), float4(0.2,1,0.2,1), float4(0.2,0.4,1,1) };\n"
        "    VSOut o; o.pos = float4(p[id], 0.0, 1.0); o.col = c[id]; return o;\n"
        "}\n"
        "float4 ps_main(VSOut i) : SV_TARGET { return i.col; }\n";

    HWND hwnd = create_window(640, 480);
    if (!hwnd) {
        std::printf("STAGE[present]: FAIL CreateWindow failed\n");
        return false;
    }

    IDXGISwapChain1 *sc1 = nullptr;
    IDXGISwapChain3 *sc3 = nullptr;
    ID3D12DescriptorHeap *rtv_heap = nullptr;
    ID3D12Resource *buffers[2] = {nullptr, nullptr};
    ID3DBlob *vs_blob = nullptr;
    ID3DBlob *ps_blob = nullptr;
    ID3DBlob *rs_blob = nullptr;
    ID3DBlob *rs_err = nullptr;
    ID3D12RootSignature *rs = nullptr;
    ID3D12PipelineState *pso = nullptr;
    bool ok = false;

    DXGI_SWAP_CHAIN_DESC1 scd{};
    scd.Width = 640;
    scd.Height = 480;
    scd.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    scd.BufferCount = 2;
    scd.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    scd.SampleDesc.Count = 1;
    scd.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;

    HRESULT hr = factory->CreateSwapChainForHwnd(queue, hwnd, &scd, nullptr, nullptr, &sc1);
    print_hr("CreateSwapChainForHwnd", hr);
    if (FAILED(hr)) goto done;

    hr = sc1->QueryInterface(IID_PPV_ARGS(&sc3));
    if (FAILED(hr)) { print_hr("QueryInterface(IDXGISwapChain3)", hr); goto done; }

    {
        D3D12_DESCRIPTOR_HEAP_DESC hd{};
        hd.NumDescriptors = 2;
        hd.Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV;
        hr = device->CreateDescriptorHeap(&hd, IID_PPV_ARGS(&rtv_heap));
        if (FAILED(hr)) { print_hr("CreateDescriptorHeap(SC_RTV)", hr); goto done; }
    }

    UINT rtv_inc = device->GetDescriptorHandleIncrementSize(D3D12_DESCRIPTOR_HEAP_TYPE_RTV);
    auto bind_backbuffers = [&]() -> bool {
        D3D12_CPU_DESCRIPTOR_HANDLE base = rtv_heap->GetCPUDescriptorHandleForHeapStart();
        for (UINT i = 0; i < 2; ++i) {
            release(buffers[i]);
            HRESULT bhr = sc3->GetBuffer(i, IID_PPV_ARGS(&buffers[i]));
            if (FAILED(bhr)) { print_hr("SwapChain::GetBuffer", bhr); return false; }
            D3D12_CPU_DESCRIPTOR_HANDLE h{ base.ptr + static_cast<SIZE_T>(i) * rtv_inc };
            device->CreateRenderTargetView(buffers[i], nullptr, h);
        }
        return true;
    };

    if (!bind_backbuffers()) goto done;

    hr = compile_hlsl(kVsPsSrc, "vs_main", "vs_5_0", &vs_blob);
    if (FAILED(hr)) goto done;
    hr = compile_hlsl(kVsPsSrc, "ps_main", "ps_5_0", &ps_blob);
    if (FAILED(hr)) goto done;

    {
        D3D12_ROOT_SIGNATURE_DESC rsd{};
        rsd.Flags = D3D12_ROOT_SIGNATURE_FLAG_NONE;
        hr = D3D12SerializeRootSignature(&rsd, D3D_ROOT_SIGNATURE_VERSION_1, &rs_blob, &rs_err);
        if (FAILED(hr)) { print_hr("D3D12SerializeRootSignature(GFX)", hr); goto done; }
        hr = device->CreateRootSignature(0, rs_blob->GetBufferPointer(), rs_blob->GetBufferSize(),
                                         IID_PPV_ARGS(&rs));
        if (FAILED(hr)) { print_hr("CreateRootSignature(GFX)", hr); goto done; }
    }

    {
        D3D12_GRAPHICS_PIPELINE_STATE_DESC pd{};
        pd.pRootSignature = rs;
        pd.VS = { vs_blob->GetBufferPointer(), vs_blob->GetBufferSize() };
        pd.PS = { ps_blob->GetBufferPointer(), ps_blob->GetBufferSize() };
        pd.BlendState.RenderTarget[0].RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL;
        pd.SampleMask = UINT_MAX;
        pd.RasterizerState.FillMode = D3D12_FILL_MODE_SOLID;
        pd.RasterizerState.CullMode = D3D12_CULL_MODE_NONE;
        pd.PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
        pd.NumRenderTargets = 1;
        pd.RTVFormats[0] = DXGI_FORMAT_B8G8R8A8_UNORM;
        pd.SampleDesc.Count = 1;
        hr = device->CreateGraphicsPipelineState(&pd, IID_PPV_ARGS(&pso));
        if (FAILED(hr)) { print_hr("CreateGraphicsPipelineState", hr); goto done; }
    }

    auto render_loop = [&](UINT count, UINT w, UINT h) -> bool {
        for (UINT f = 0; f < count; ++f) {
            pump_messages();
            UINT idx = sc3->GetCurrentBackBufferIndex();
            hr = alloc->Reset();
            if (FAILED(hr)) { print_hr("Alloc::Reset(Present)", hr); return false; }
            hr = list->Reset(alloc, pso);
            if (FAILED(hr)) { print_hr("List::Reset(Present)", hr); return false; }

            D3D12_RESOURCE_BARRIER to_rt = make_transition(buffers[idx],
                                                           D3D12_RESOURCE_STATE_PRESENT,
                                                           D3D12_RESOURCE_STATE_RENDER_TARGET);
            list->ResourceBarrier(1, &to_rt);

            D3D12_CPU_DESCRIPTOR_HANDLE rtv{
                rtv_heap->GetCPUDescriptorHandleForHeapStart().ptr + static_cast<SIZE_T>(idx) * rtv_inc
            };
            float clear[4] = { 0.08f, 0.12f + 0.005f * (f % 40), 0.22f, 1.0f };
            list->ClearRenderTargetView(rtv, clear, 0, nullptr);

            D3D12_VIEWPORT vp{ 0.0f, 0.0f, static_cast<float>(w), static_cast<float>(h), 0.0f, 1.0f };
            D3D12_RECT sc_rect{ 0, 0, static_cast<LONG>(w), static_cast<LONG>(h) };
            list->RSSetViewports(1, &vp);
            list->RSSetScissorRects(1, &sc_rect);
            list->OMSetRenderTargets(1, &rtv, FALSE, nullptr);
            list->SetGraphicsRootSignature(rs);
            list->IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
            list->DrawInstanced(3, 1, 0, 0);

            D3D12_RESOURCE_BARRIER to_pres = make_transition(buffers[idx],
                                                             D3D12_RESOURCE_STATE_RENDER_TARGET,
                                                             D3D12_RESOURCE_STATE_PRESENT);
            list->ResourceBarrier(1, &to_pres);

            hr = list->Close();
            if (FAILED(hr)) { print_hr("List::Close(Present)", hr); return false; }

            ID3D12CommandList *lists[] = { list };
            queue->ExecuteCommandLists(1, lists);

            hr = sc3->Present(1, 0);
            if (FAILED(hr)) { print_hr("SwapChain::Present", hr); return false; }
            if (!wait_for_fence(queue, fence, fence_ev, fence_val, 5000))
                return false;
        }
        return true;
    };

    if (!render_loop(frames, 640, 480))
        goto done;

    // Exercise ResizeBuffers to verify shared-blob recreation & fd lifecycle.
    release(buffers[0]);
    release(buffers[1]);
    hr = sc3->ResizeBuffers(2, 800, 600, DXGI_FORMAT_B8G8R8A8_UNORM, 0);
    print_hr("SwapChain::ResizeBuffers(800x600)", hr);
    if (FAILED(hr)) goto done;
    if (!bind_backbuffers()) goto done;
    if (!render_loop(10, 800, 600)) goto done;

    std::printf("STAGE[present]: PASS frames=%u+10\n", frames);
    ok = true;

done:
    wait_for_fence(queue, fence, fence_ev, fence_val, 5000);
    release(pso);
    release(rs);
    release(rs_err);
    release(rs_blob);
    release(ps_blob);
    release(vs_blob);
    release(buffers[0]);
    release(buffers[1]);
    release(rtv_heap);
    release(sc3);
    release(sc1);
    DestroyWindow(hwnd);
    if (!ok)
        std::printf("STAGE[present]: FAIL\n");
    return ok;
}

int main(int argc, char **argv)
{
    bool do_present = false;
    bool allow_any = false;
    UINT frames = 30;
    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--present") == 0)
            do_present = true;
        else if (std::strcmp(argv[i], "--headless") == 0)
            do_present = false;
        else if (std::strcmp(argv[i], "--allow-any") == 0)
            allow_any = true;
        else if (std::strcmp(argv[i], "--frames") == 0 && i + 1 < argc)
            frames = static_cast<UINT>(std::atoi(argv[++i]));
    }

    DWORD session_id = 0;
    ProcessIdToSessionId(GetCurrentProcessId(), &session_id);
    std::printf("SESSION_ID: %lu\n", static_cast<unsigned long>(session_id));

    UINT display_count = 0;
    for (DWORD i = 0; ; ++i) {
        DISPLAY_DEVICEA dd{};
        dd.cb = sizeof(dd);
        if (!EnumDisplayDevicesA(nullptr, i, &dd, 0))
            break;
        ++display_count;
        std::printf("DISPLAY[%lu]: name=%s string=%s flags=0x%lx\n",
                    static_cast<unsigned long>(i), dd.DeviceName, dd.DeviceString,
                    static_cast<unsigned long>(dd.StateFlags));
    }
    std::printf("DISPLAY_COUNT: %u\n", display_count);

    IDXGIFactory4 *factory = nullptr;
    HRESULT hr = CreateDXGIFactory2(0, IID_PPV_ARGS(&factory));
    print_hr("CreateDXGIFactory2", hr);
    if (FAILED(hr)) {
        std::printf("RESULT: FAIL step=factory hr=0x%08lx\n", static_cast<unsigned long>(hr));
        return 1;
    }

    IDXGIAdapter1 *target_adapter = nullptr;
    for (UINT idx = 0; ; ++idx) {
        IDXGIAdapter1 *a = nullptr;
        if (factory->EnumAdapters1(idx, &a) == DXGI_ERROR_NOT_FOUND)
            break;
        DXGI_ADAPTER_DESC1 desc{};
        a->GetDesc1(&desc);
        std::printf("ADAPTER[%u]: vendor=0x%04x device=0x%04x flags=0x%x vram_mb=%llu desc=%ls\n",
                    idx, desc.VendorId, desc.DeviceId, desc.Flags,
                    static_cast<unsigned long long>(desc.DedicatedVideoMemory / (1024 * 1024)),
                    desc.Description);
        if (!target_adapter && desc.VendorId == kVirtioVendor && desc.DeviceId == kVirtioDevice) {
            target_adapter = a;
            continue;
        }
        if (!target_adapter && allow_any && !(desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE)) {
            target_adapter = a;
            continue;
        }
        release(a);
    }

    if (!target_adapter) {
        std::printf("STAGE[device]: FAIL VirtIO adapter 0x1af4:0x1050 not found\n");
        std::printf("RESULT: FAIL step=adapter_not_found hr=0x%08lx\n",
                    static_cast<unsigned long>(DXGI_ERROR_NOT_FOUND));
        release(factory);
        return 2;
    }

    ID3D12Device *device = nullptr;
    hr = D3D12CreateDevice(target_adapter, D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&device));
    print_hr("D3D12CreateDevice(FL_11_0)", hr);
    if (FAILED(hr)) {
        std::printf("STAGE[device]: FAIL hr=0x%08lx\n", static_cast<unsigned long>(hr));
        std::printf("RESULT: FAIL step=device hr=0x%08lx\n", static_cast<unsigned long>(hr));
        release(target_adapter);
        release(factory);
        return 3;
    }
    std::printf("STAGE[device]: PASS\n");
    dump_features(device);

    ID3D12CommandQueue *queue = nullptr;
    ID3D12CommandAllocator *alloc = nullptr;
    ID3D12GraphicsCommandList *list = nullptr;
    ID3D12Fence *fence = nullptr;
    HANDLE fence_ev = CreateEventA(nullptr, FALSE, FALSE, nullptr);
    UINT64 fence_val = 0;
    bool all_ok = false;

    D3D12_COMMAND_QUEUE_DESC qd{};
    qd.Type = D3D12_COMMAND_LIST_TYPE_DIRECT;
    hr = device->CreateCommandQueue(&qd, IID_PPV_ARGS(&queue));
    if (FAILED(hr)) { print_hr("CreateCommandQueue", hr); goto cleanup; }

    hr = device->CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_DIRECT, IID_PPV_ARGS(&alloc));
    if (FAILED(hr)) { print_hr("CreateCommandAllocator", hr); goto cleanup; }

    hr = device->CreateCommandList(0, D3D12_COMMAND_LIST_TYPE_DIRECT, alloc, nullptr, IID_PPV_ARGS(&list));
    if (FAILED(hr)) { print_hr("CreateCommandList", hr); goto cleanup; }
    list->Close();

    hr = device->CreateFence(0, D3D12_FENCE_FLAG_NONE, IID_PPV_ARGS(&fence));
    if (FAILED(hr)) { print_hr("CreateFence", hr); goto cleanup; }
    if (!fence_ev) { std::printf("CreateEventA failed\n"); goto cleanup; }

    {
        double fence_ms = 0.0;
        if (!wait_for_fence(queue, fence, fence_ev, fence_val, 5000, &fence_ms)) {
            std::printf("STAGE[fence_event]: FAIL\n");
            goto cleanup;
        }
        std::printf("STAGE[fence_event]: PASS elapsed_ms=%.2f\n", fence_ms);
    }

    all_ok = test_upload_readback(device, queue, alloc, list, fence, fence_ev, fence_val);
    if (all_ok)
        all_ok = test_rtv_clear_readback(device, queue, alloc, list, fence, fence_ev, fence_val);
    if (all_ok)
        all_ok = test_compute_uav(device, queue, alloc, list, fence, fence_ev, fence_val);
    if (all_ok) {
        if (do_present)
            all_ok = test_present(device, queue, alloc, list, fence, fence_ev, fence_val, factory, frames);
        else
            std::printf("STAGE[present]: SKIPPED\n");
    }

cleanup:
    if (fence_ev) CloseHandle(fence_ev);
    release(fence);
    release(list);
    release(alloc);
    release(queue);
    release(device);
    release(target_adapter);
    release(factory);

    if (all_ok) {
        std::printf("RESULT: PASS\n");
        return 0;
    }
    std::printf("RESULT: FAIL step=runtime hr=0x%08lx\n", static_cast<unsigned long>(hr));
    return 4;
}
