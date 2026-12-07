#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <d3d12.h>
#include <dxgi1_6.h>
#include <d3d11.h>
#include <d3d11on12.h>
#include <d3d9.h>
#include <d3d9on12.h>
#include <dxcapi.h>
#include <wrl/client.h>

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

using Microsoft::WRL::ComPtr;

static void PrintHr(const char* step, HRESULT hr) {
    std::printf("FAIL: %s hr=0x%08X\n", step, static_cast<unsigned>(hr));
    std::fflush(stdout);
}

#define CHECK_HR(step, expr) do { \
    HRESULT _hr = (expr); \
    if (FAILED(_hr)) { PrintHr(step, _hr); return false; } \
} while (0)

struct DxcHelper {
    HMODULE mod = nullptr;
    ComPtr<IDxcUtils> utils;
    ComPtr<IDxcCompiler3> compiler;

    bool Init() {
        mod = LoadLibraryW(L"dxcompiler.dll");
        if (!mod) {
            std::printf("FAIL: LoadLibraryW(dxcompiler.dll) err=%lu\n", GetLastError());
            return false;
        }
        auto createFn = reinterpret_cast<DxcCreateInstanceProc>(GetProcAddress(mod, "DxcCreateInstance"));
        if (!createFn) {
            std::printf("FAIL: GetProcAddress(DxcCreateInstance)\n");
            return false;
        }
        CHECK_HR("DxcCreateInstance(CLSID_DxcUtils)", createFn(CLSID_DxcUtils, IID_PPV_ARGS(&utils)));
        CHECK_HR("DxcCreateInstance(CLSID_DxcCompiler)", createFn(CLSID_DxcCompiler, IID_PPV_ARGS(&compiler)));
        return true;
    }

    bool Compile(const char* src, const wchar_t* entry, const wchar_t* profile, std::vector<uint8_t>& outDxil) {
        ComPtr<IDxcBlobEncoding> srcBlob;
        CHECK_HR("CreateBlobFromPinned", utils->CreateBlobFromPinned(src, static_cast<UINT32>(std::strlen(src)), DXC_CP_UTF8, &srcBlob));

        DxcBuffer buf{};
        buf.Ptr = srcBlob->GetBufferPointer();
        buf.Size = srcBlob->GetBufferSize();
        buf.Encoding = DXC_CP_UTF8;

        const wchar_t* args[] = { L"-E", entry, L"-T", profile, L"-O3" };
        ComPtr<IDxcResult> result;
        CHECK_HR("IDxcCompiler3::Compile", compiler->Compile(&buf, args, _countof(args), nullptr, IID_PPV_ARGS(&result)));

        HRESULT status = S_OK;
        CHECK_HR("IDxcResult::GetStatus", result->GetStatus(&status));
        if (FAILED(status)) {
            ComPtr<IDxcBlobUtf8> err;
            if (SUCCEEDED(result->GetOutput(DXC_OUT_ERRORS, IID_PPV_ARGS(&err), nullptr)) && err && err->GetStringLength() > 0) {
                std::printf("DXC compile error (%ls %ls): %s\n", profile, entry, err->GetStringPointer());
            }
            PrintHr("DXC status", status);
            return false;
        }

        ComPtr<IDxcBlob> obj;
        CHECK_HR("IDxcResult::GetOutput(DXC_OUT_OBJECT)", result->GetOutput(DXC_OUT_OBJECT, IID_PPV_ARGS(&obj), nullptr));
        outDxil.resize(obj->GetBufferSize());
        std::memcpy(outDxil.data(), obj->GetBufferPointer(), obj->GetBufferSize());
        return true;
    }
};

struct GpuCtx {
    ComPtr<IDXGIFactory4> factory;
    ComPtr<IDXGIAdapter1> adapter;
    ComPtr<ID3D12Device> device;
    ComPtr<ID3D12CommandQueue> queue;
    ComPtr<ID3D12CommandAllocator> alloc;
    ComPtr<ID3D12GraphicsCommandList> cmd;
    ComPtr<ID3D12Fence> fence;
    HANDLE fenceEvent = nullptr;
    UINT64 fenceVal = 0;

    ~GpuCtx() {
        if (fenceEvent) CloseHandle(fenceEvent);
    }

    bool Init() {
        CHECK_HR("CreateDXGIFactory2", CreateDXGIFactory2(0, IID_PPV_ARGS(&factory)));
        for (UINT i = 0;; ++i) {
            ComPtr<IDXGIAdapter1> cand;
            if (factory->EnumAdapters1(i, &cand) == DXGI_ERROR_NOT_FOUND) break;
            DXGI_ADAPTER_DESC1 desc{};
            cand->GetDesc1(&desc);
            if (desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) continue;
            if (SUCCEEDED(D3D12CreateDevice(cand.Get(), D3D_FEATURE_LEVEL_12_0, IID_PPV_ARGS(&device)))) {
                adapter = cand;
                std::printf("ADAPTER: %ls Vendor=0x%04X Device=0x%04X\n", desc.Description, desc.VendorId, desc.DeviceId);
                break;
            }
        }
        if (!device) {
            std::printf("FAIL: No hardware D3D12 adapter found\n");
            return false;
        }
        D3D12_COMMAND_QUEUE_DESC qd{};
        qd.Type = D3D12_COMMAND_LIST_TYPE_DIRECT;
        CHECK_HR("CreateCommandQueue", device->CreateCommandQueue(&qd, IID_PPV_ARGS(&queue)));
        CHECK_HR("CreateCommandAllocator", device->CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_DIRECT, IID_PPV_ARGS(&alloc)));
        CHECK_HR("CreateCommandList", device->CreateCommandList(0, D3D12_COMMAND_LIST_TYPE_DIRECT, alloc.Get(), nullptr, IID_PPV_ARGS(&cmd)));
        CHECK_HR("CloseInitialCmd", cmd->Close());
        CHECK_HR("CreateFence", device->CreateFence(0, D3D12_FENCE_FLAG_NONE, IID_PPV_ARGS(&fence)));
        fenceEvent = CreateEventW(nullptr, FALSE, FALSE, nullptr);
        return fenceEvent != nullptr;
    }

    bool FlushAndWait() {
        UINT64 target = ++fenceVal;
        CHECK_HR("Queue::Signal", queue->Signal(fence.Get(), target));
        if (fence->GetCompletedValue() < target) {
            CHECK_HR("Fence::SetEventOnCompletion", fence->SetEventOnCompletion(target, fenceEvent));
            DWORD w = WaitForSingleObject(fenceEvent, 10000);
            if (w != WAIT_OBJECT_0) {
                std::printf("FAIL: Fence wait timeout/error=%lu\n", w);
                return false;
            }
        }
        return true;
    }
};

static D3D12_RESOURCE_BARRIER MakeTransition(ID3D12Resource* res, D3D12_RESOURCE_STATES before, D3D12_RESOURCE_STATES after) {
    D3D12_RESOURCE_BARRIER b{};
    b.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
    b.Transition.pResource = res;
    b.Transition.Subresource = D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;
    b.Transition.StateBefore = before;
    b.Transition.StateAfter = after;
    return b;
}

static bool TestCaps(GpuCtx& g, D3D_SHADER_MODEL& outHighestSm, bool& outHasWave, bool& outHasAtomic64) {
    D3D12_FEATURE_DATA_SHADER_MODEL sm{};
    sm.HighestShaderModel = D3D_SHADER_MODEL_6_6;
    if (FAILED(g.device->CheckFeatureSupport(D3D12_FEATURE_SHADER_MODEL, &sm, sizeof(sm)))) {
        sm.HighestShaderModel = D3D_SHADER_MODEL_6_0;
        if (FAILED(g.device->CheckFeatureSupport(D3D12_FEATURE_SHADER_MODEL, &sm, sizeof(sm)))) {
            sm.HighestShaderModel = D3D_SHADER_MODEL_5_1;
            CHECK_HR("CheckFeatureSupport(SHADER_MODEL 5_1)", g.device->CheckFeatureSupport(D3D12_FEATURE_SHADER_MODEL, &sm, sizeof(sm)));
        }
    }
    outHighestSm = sm.HighestShaderModel;

    D3D12_FEATURE_DATA_D3D12_OPTIONS1 opt1{};
    g.device->CheckFeatureSupport(D3D12_FEATURE_D3D12_OPTIONS1, &opt1, sizeof(opt1));
    outHasWave = (opt1.WaveOps != FALSE);

    D3D12_FEATURE_DATA_D3D12_OPTIONS4 opt4{};
    g.device->CheckFeatureSupport(D3D12_FEATURE_D3D12_OPTIONS4, &opt4, sizeof(opt4));

    D3D12_FEATURE_DATA_D3D12_OPTIONS9 opt9{};
    g.device->CheckFeatureSupport(D3D12_FEATURE_D3D12_OPTIONS9, &opt9, sizeof(opt9));
    outHasAtomic64 = (opt9.AtomicInt64OnGroupSharedSupported != FALSE) || (opt9.AtomicInt64OnTypedResourceSupported != FALSE);

    std::printf("CAPS: HighestShaderModel=0x%X WaveOps=%d WaveLaneMin=%u Int64=%d Native16=%d Atomic64Typed=%d Atomic64Group=%d\n",
                static_cast<unsigned>(outHighestSm), opt1.WaveOps ? 1 : 0, opt1.WaveLaneCountMin,
                opt1.Int64ShaderOps ? 1 : 0, opt4.Native16BitShaderOpsSupported ? 1 : 0,
                opt9.AtomicInt64OnTypedResourceSupported ? 1 : 0, opt9.AtomicInt64OnGroupSharedSupported ? 1 : 0);
    return true;
}

static bool TestDxilGraphics(GpuCtx& g, DxcHelper& dxc) {
    const char* hlsl = R"(
        cbuffer Params : register(b0) { float4 tint; };
        struct VSOut { float4 pos : SV_POSITION; float4 col : COLOR0; };
        VSOut VSMain(uint id : SV_VertexID) {
            float2 p[3] = { float2(-1.0, -1.0), float2(-1.0, 3.0), float2(3.0, -1.0) };
            VSOut o;
            o.pos = float4(p[id], 0.0, 1.0);
            o.col = tint;
            return o;
        }
        float4 PSMain(VSOut i) : SV_TARGET {
            return i.col;
        }
    )";

    std::vector<uint8_t> vs, ps;
    if (!dxc.Compile(hlsl, L"VSMain", L"vs_6_0", vs)) return false;
    if (!dxc.Compile(hlsl, L"PSMain", L"ps_6_0", ps)) return false;

    D3D12_ROOT_PARAMETER rp{};
    rp.ParameterType = D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS;
    rp.Constants.ShaderRegister = 0;
    rp.Constants.RegisterSpace = 0;
    rp.Constants.Num32BitValues = 4;
    rp.ShaderVisibility = D3D12_SHADER_VISIBILITY_ALL;

    D3D12_ROOT_SIGNATURE_DESC rsDesc{};
    rsDesc.NumParameters = 1;
    rsDesc.pParameters = &rp;

    ComPtr<ID3DBlob> rsBlob, rsErr;
    CHECK_HR("SerializeRootSignature(Gfx)", D3D12SerializeRootSignature(&rsDesc, D3D_ROOT_SIGNATURE_VERSION_1, &rsBlob, &rsErr));
    ComPtr<ID3D12RootSignature> rs;
    CHECK_HR("CreateRootSignature(Gfx)", g.device->CreateRootSignature(0, rsBlob->GetBufferPointer(), rsBlob->GetBufferSize(), IID_PPV_ARGS(&rs)));

    D3D12_GRAPHICS_PIPELINE_STATE_DESC psoDesc{};
    psoDesc.pRootSignature = rs.Get();
    psoDesc.VS = { vs.data(), vs.size() };
    psoDesc.PS = { ps.data(), ps.size() };
    psoDesc.BlendState.RenderTarget[0].RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL;
    psoDesc.SampleMask = UINT_MAX;
    psoDesc.RasterizerState.FillMode = D3D12_FILL_MODE_SOLID;
    psoDesc.RasterizerState.CullMode = D3D12_CULL_MODE_NONE;
    psoDesc.PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
    psoDesc.NumRenderTargets = 1;
    psoDesc.RTVFormats[0] = DXGI_FORMAT_R8G8B8A8_UNORM;
    psoDesc.SampleDesc.Count = 1;

    ComPtr<ID3D12PipelineState> pso;
    CHECK_HR("CreateGraphicsPipelineState(DXIL vs_6_0/ps_6_0)", g.device->CreateGraphicsPipelineState(&psoDesc, IID_PPV_ARGS(&pso)));

    D3D12_HEAP_PROPERTIES defHeap{};
    defHeap.Type = D3D12_HEAP_TYPE_DEFAULT;
    D3D12_RESOURCE_DESC rtDesc{};
    rtDesc.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
    rtDesc.Width = 64;
    rtDesc.Height = 64;
    rtDesc.DepthOrArraySize = 1;
    rtDesc.MipLevels = 1;
    rtDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    rtDesc.SampleDesc.Count = 1;
    rtDesc.Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;

    ComPtr<ID3D12Resource> rt;
    CHECK_HR("CreateCommittedResource(RT)", g.device->CreateCommittedResource(&defHeap, D3D12_HEAP_FLAG_NONE, &rtDesc, D3D12_RESOURCE_STATE_RENDER_TARGET, nullptr, IID_PPV_ARGS(&rt)));

    D3D12_DESCRIPTOR_HEAP_DESC rtvHeapDesc{};
    rtvHeapDesc.NumDescriptors = 1;
    rtvHeapDesc.Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV;
    ComPtr<ID3D12DescriptorHeap> rtvHeap;
    CHECK_HR("CreateDescriptorHeap(RTV)", g.device->CreateDescriptorHeap(&rtvHeapDesc, IID_PPV_ARGS(&rtvHeap)));
    g.device->CreateRenderTargetView(rt.Get(), nullptr, rtvHeap->GetCPUDescriptorHandleForHeapStart());

    D3D12_PLACED_SUBRESOURCE_FOOTPRINT fp{};
    UINT64 totalBytes = 0;
    g.device->GetCopyableFootprints(&rtDesc, 0, 1, 0, &fp, nullptr, nullptr, &totalBytes);

    D3D12_HEAP_PROPERTIES rbHeap{};
    rbHeap.Type = D3D12_HEAP_TYPE_READBACK;
    D3D12_RESOURCE_DESC rbDesc{};
    rbDesc.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
    rbDesc.Width = totalBytes;
    rbDesc.Height = 1;
    rbDesc.DepthOrArraySize = 1;
    rbDesc.MipLevels = 1;
    rbDesc.SampleDesc.Count = 1;
    rbDesc.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;

    ComPtr<ID3D12Resource> rb;
    CHECK_HR("CreateCommittedResource(RB)", g.device->CreateCommittedResource(&rbHeap, D3D12_HEAP_FLAG_NONE, &rbDesc, D3D12_RESOURCE_STATE_COPY_DEST, nullptr, IID_PPV_ARGS(&rb)));

    CHECK_HR("ResetAlloc(Gfx)", g.alloc->Reset());
    CHECK_HR("ResetCmd(Gfx)", g.cmd->Reset(g.alloc.Get(), pso.Get()));

    D3D12_VIEWPORT vp{ 0.0f, 0.0f, 64.0f, 64.0f, 0.0f, 1.0f };
    D3D12_RECT sc{ 0, 0, 64, 64 };
    g.cmd->RSSetViewports(1, &vp);
    g.cmd->RSSetScissorRects(1, &sc);
    auto rtvH = rtvHeap->GetCPUDescriptorHandleForHeapStart();
    g.cmd->OMSetRenderTargets(1, &rtvH, FALSE, nullptr);
    g.cmd->SetGraphicsRootSignature(rs.Get());
    float tint[4] = { 0.2f, 0.6f, 0.8f, 1.0f };
    g.cmd->SetGraphicsRoot32BitConstants(0, 4, tint, 0);
    g.cmd->IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    g.cmd->DrawInstanced(3, 1, 0, 0);

    auto b1 = MakeTransition(rt.Get(), D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_COPY_SOURCE);
    g.cmd->ResourceBarrier(1, &b1);

    D3D12_TEXTURE_COPY_LOCATION dstLoc{};
    dstLoc.pResource = rb.Get();
    dstLoc.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT;
    dstLoc.PlacedFootprint = fp;
    D3D12_TEXTURE_COPY_LOCATION srcLoc{};
    srcLoc.pResource = rt.Get();
    srcLoc.Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX;
    srcLoc.SubresourceIndex = 0;
    g.cmd->CopyTextureRegion(&dstLoc, 0, 0, 0, &srcLoc, nullptr);

    CHECK_HR("CloseCmd(Gfx)", g.cmd->Close());
    ID3D12CommandList* lists[] = { g.cmd.Get() };
    g.queue->ExecuteCommandLists(1, lists);
    if (!g.FlushAndWait()) return false;

    uint8_t* ptr = nullptr;
    CHECK_HR("Map(RB Gfx)", rb->Map(0, nullptr, reinterpret_cast<void**>(&ptr)));
    const uint8_t* px = ptr + 32 * fp.Footprint.RowPitch + 32 * 4;
    int r = px[0], gr = px[1], b = px[2], a = px[3];
    rb->Unmap(0, nullptr);

    bool ok = (std::abs(r - 51) <= 2 && std::abs(gr - 153) <= 2 && std::abs(b - 204) <= 2 && a == 255);
    std::printf("TEST[dxil_gfx_sm60]: %s pixel=(%d,%d,%d,%d) expected=(51,153,204,255)\n", ok ? "PASS" : "FAIL", r, gr, b, a);
    return ok;
}

static bool TestDxilWaveCompute(GpuCtx& g, DxcHelper& dxc) {
    const char* hlsl = R"(
        RWStructuredBuffer<uint> outBuf : register(u0);
        [numthreads(64, 1, 1)]
        void CSMain(uint3 tid : SV_DispatchThreadID) {
            uint lane = WaveGetLaneIndex();
            uint cnt  = WaveGetLaneCount();
            uint sum  = WaveActiveSum(lane + 1u);
            uint mx   = WaveActiveMax(lane);
            if (tid.x == 0) {
                outBuf[0] = cnt;
                outBuf[1] = sum;
                outBuf[2] = mx;
                outBuf[3] = 0x5A5A1234u;
            }
        }
    )";

    std::vector<uint8_t> cs;
    if (!dxc.Compile(hlsl, L"CSMain", L"cs_6_0", cs)) return false;

    D3D12_ROOT_PARAMETER rp{};
    rp.ParameterType = D3D12_ROOT_PARAMETER_TYPE_UAV;
    rp.Descriptor.ShaderRegister = 0;
    rp.Descriptor.RegisterSpace = 0;
    rp.ShaderVisibility = D3D12_SHADER_VISIBILITY_ALL;

    D3D12_ROOT_SIGNATURE_DESC rsDesc{};
    rsDesc.NumParameters = 1;
    rsDesc.pParameters = &rp;

    ComPtr<ID3DBlob> rsBlob, rsErr;
    CHECK_HR("SerializeRootSignature(Wave)", D3D12SerializeRootSignature(&rsDesc, D3D_ROOT_SIGNATURE_VERSION_1, &rsBlob, &rsErr));
    ComPtr<ID3D12RootSignature> rs;
    CHECK_HR("CreateRootSignature(Wave)", g.device->CreateRootSignature(0, rsBlob->GetBufferPointer(), rsBlob->GetBufferSize(), IID_PPV_ARGS(&rs)));

    D3D12_COMPUTE_PIPELINE_STATE_DESC psoDesc{};
    psoDesc.pRootSignature = rs.Get();
    psoDesc.CS = { cs.data(), cs.size() };
    ComPtr<ID3D12PipelineState> pso;
    CHECK_HR("CreateComputePipelineState(DXIL cs_6_0 Wave)", g.device->CreateComputePipelineState(&psoDesc, IID_PPV_ARGS(&pso)));

    D3D12_HEAP_PROPERTIES defHeap{}; defHeap.Type = D3D12_HEAP_TYPE_DEFAULT;
    D3D12_HEAP_PROPERTIES rbHeap{};  rbHeap.Type  = D3D12_HEAP_TYPE_READBACK;
    D3D12_RESOURCE_DESC bufDesc{};
    bufDesc.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
    bufDesc.Width = 256;
    bufDesc.Height = 1;
    bufDesc.DepthOrArraySize = 1;
    bufDesc.MipLevels = 1;
    bufDesc.SampleDesc.Count = 1;
    bufDesc.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
    bufDesc.Flags = D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS;

    ComPtr<ID3D12Resource> uavBuf, rbBuf;
    CHECK_HR("CreateCommittedResource(UAV)", g.device->CreateCommittedResource(&defHeap, D3D12_HEAP_FLAG_NONE, &bufDesc, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, nullptr, IID_PPV_ARGS(&uavBuf)));
    bufDesc.Flags = D3D12_RESOURCE_FLAG_NONE;
    CHECK_HR("CreateCommittedResource(RB Wave)", g.device->CreateCommittedResource(&rbHeap, D3D12_HEAP_FLAG_NONE, &bufDesc, D3D12_RESOURCE_STATE_COPY_DEST, nullptr, IID_PPV_ARGS(&rbBuf)));

    CHECK_HR("ResetAlloc(Wave)", g.alloc->Reset());
    CHECK_HR("ResetCmd(Wave)", g.cmd->Reset(g.alloc.Get(), pso.Get()));
    g.cmd->SetComputeRootSignature(rs.Get());
    g.cmd->SetComputeRootUnorderedAccessView(0, uavBuf->GetGPUVirtualAddress());
    g.cmd->Dispatch(1, 1, 1);

    auto b = MakeTransition(uavBuf.Get(), D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_COPY_SOURCE);
    g.cmd->ResourceBarrier(1, &b);
    g.cmd->CopyBufferRegion(rbBuf.Get(), 0, uavBuf.Get(), 0, 16);
    CHECK_HR("CloseCmd(Wave)", g.cmd->Close());

    ID3D12CommandList* lists[] = { g.cmd.Get() };
    g.queue->ExecuteCommandLists(1, lists);
    if (!g.FlushAndWait()) return false;

    uint32_t* p = nullptr;
    CHECK_HR("Map(RB Wave)", rbBuf->Map(0, nullptr, reinterpret_cast<void**>(&p)));
    uint32_t cnt = p[0], sum = p[1], maxLane = p[2], magic = p[3];
    rbBuf->Unmap(0, nullptr);

    uint32_t expectedSum = cnt * (cnt + 1u) / 2u;
    bool ok = (cnt >= 4 && cnt <= 128 && sum == expectedSum && maxLane == cnt - 1u && magic == 0x5A5A1234u);
    std::printf("TEST[dxil_wave_cs60]: %s laneCount=%u waveSum=%u (expected=%u) maxLane=%u magic=0x%08X\n",
                ok ? "PASS" : "FAIL", cnt, sum, expectedSum, maxLane, magic);
    return ok;
}

static bool TestDxilAtomic64(GpuCtx& g, DxcHelper& dxc, D3D_SHADER_MODEL highestSm, bool hasAtomic64) {
    if (highestSm < D3D_SHADER_MODEL_6_6 || !hasAtomic64) {
        std::printf("TEST[dxil_atomic64_cs66]: SKIP highestSm=0x%X hasAtomic64=%d\n", static_cast<unsigned>(highestSm), hasAtomic64 ? 1 : 0);
        return true;
    }
    const char* hlsl = R"(
        RWStructuredBuffer<uint64_t> outBuf : register(u0);
        groupshared uint64_t gsSum;
        [numthreads(64, 1, 1)]
        void CSMain(uint3 gtid : SV_GroupThreadID) {
            if (gtid.x == 0) gsSum = 0;
            GroupMemoryBarrierWithGroupSync();
            uint64_t addVal = (1ULL << 33) + uint64_t(gtid.x + 1u);
            InterlockedAdd(gsSum, addVal);
            GroupMemoryBarrierWithGroupSync();
            if (gtid.x == 0) outBuf[0] = gsSum;
        }
    )";

    std::vector<uint8_t> cs;
    if (!dxc.Compile(hlsl, L"CSMain", L"cs_6_6", cs)) return false;

    D3D12_ROOT_PARAMETER rp{};
    rp.ParameterType = D3D12_ROOT_PARAMETER_TYPE_UAV;
    rp.Descriptor.ShaderRegister = 0;
    rp.ShaderVisibility = D3D12_SHADER_VISIBILITY_ALL;

    D3D12_ROOT_SIGNATURE_DESC rsDesc{};
    rsDesc.NumParameters = 1;
    rsDesc.pParameters = &rp;

    ComPtr<ID3DBlob> rsBlob, rsErr;
    CHECK_HR("SerializeRootSignature(A64)", D3D12SerializeRootSignature(&rsDesc, D3D_ROOT_SIGNATURE_VERSION_1, &rsBlob, &rsErr));
    ComPtr<ID3D12RootSignature> rs;
    CHECK_HR("CreateRootSignature(A64)", g.device->CreateRootSignature(0, rsBlob->GetBufferPointer(), rsBlob->GetBufferSize(), IID_PPV_ARGS(&rs)));

    D3D12_COMPUTE_PIPELINE_STATE_DESC psoDesc{};
    psoDesc.pRootSignature = rs.Get();
    psoDesc.CS = { cs.data(), cs.size() };
    ComPtr<ID3D12PipelineState> pso;
    CHECK_HR("CreateComputePipelineState(DXIL cs_6_6 Atomic64)", g.device->CreateComputePipelineState(&psoDesc, IID_PPV_ARGS(&pso)));

    D3D12_HEAP_PROPERTIES defHeap{}; defHeap.Type = D3D12_HEAP_TYPE_DEFAULT;
    D3D12_HEAP_PROPERTIES rbHeap{};  rbHeap.Type  = D3D12_HEAP_TYPE_READBACK;
    D3D12_RESOURCE_DESC bufDesc{};
    bufDesc.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
    bufDesc.Width = 256;
    bufDesc.Height = 1;
    bufDesc.DepthOrArraySize = 1;
    bufDesc.MipLevels = 1;
    bufDesc.SampleDesc.Count = 1;
    bufDesc.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
    bufDesc.Flags = D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS;

    ComPtr<ID3D12Resource> uavBuf, rbBuf;
    CHECK_HR("CreateCommittedResource(UAV A64)", g.device->CreateCommittedResource(&defHeap, D3D12_HEAP_FLAG_NONE, &bufDesc, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, nullptr, IID_PPV_ARGS(&uavBuf)));
    bufDesc.Flags = D3D12_RESOURCE_FLAG_NONE;
    CHECK_HR("CreateCommittedResource(RB A64)", g.device->CreateCommittedResource(&rbHeap, D3D12_HEAP_FLAG_NONE, &bufDesc, D3D12_RESOURCE_STATE_COPY_DEST, nullptr, IID_PPV_ARGS(&rbBuf)));

    CHECK_HR("ResetAlloc(A64)", g.alloc->Reset());
    CHECK_HR("ResetCmd(A64)", g.cmd->Reset(g.alloc.Get(), pso.Get()));
    g.cmd->SetComputeRootSignature(rs.Get());
    g.cmd->SetComputeRootUnorderedAccessView(0, uavBuf->GetGPUVirtualAddress());
    g.cmd->Dispatch(1, 1, 1);

    auto b = MakeTransition(uavBuf.Get(), D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_COPY_SOURCE);
    g.cmd->ResourceBarrier(1, &b);
    g.cmd->CopyBufferRegion(rbBuf.Get(), 0, uavBuf.Get(), 0, 8);
    CHECK_HR("CloseCmd(A64)", g.cmd->Close());

    ID3D12CommandList* lists[] = { g.cmd.Get() };
    g.queue->ExecuteCommandLists(1, lists);
    if (!g.FlushAndWait()) return false;

    uint64_t* p = nullptr;
    CHECK_HR("Map(RB A64)", rbBuf->Map(0, nullptr, reinterpret_cast<void**>(&p)));
    uint64_t got = p[0];
    rbBuf->Unmap(0, nullptr);

    uint64_t expected = (64ULL * (1ULL << 33)) + (64ULL * 65ULL / 2ULL);
    bool ok = (got == expected);
    std::printf("TEST[dxil_atomic64_cs66]: %s got=0x%016llX expected=0x%016llX\n",
                ok ? "PASS" : "FAIL", static_cast<unsigned long long>(got), static_cast<unsigned long long>(expected));
    return ok;
}

static bool TestD3D11On12(GpuCtx& g) {
    ComPtr<ID3D11Device> d3d11Dev;
    ComPtr<ID3D11DeviceContext> d3d11Ctx;
    IUnknown* queues[] = { g.queue.Get() };
    D3D_FEATURE_LEVEL flOut = D3D_FEATURE_LEVEL_11_0;
    CHECK_HR("D3D11On12CreateDevice", D3D11On12CreateDevice(g.device.Get(), 0, nullptr, 0, queues, 1, 0, &d3d11Dev, &d3d11Ctx, &flOut));

    ComPtr<ID3D11On12Device> d3d11On12;
    CHECK_HR("QI(ID3D11On12Device)", d3d11Dev.As(&d3d11On12));

    D3D12_HEAP_PROPERTIES defHeap{}; defHeap.Type = D3D12_HEAP_TYPE_DEFAULT;
    D3D12_RESOURCE_DESC texDesc{};
    texDesc.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
    texDesc.Width = 64;
    texDesc.Height = 64;
    texDesc.DepthOrArraySize = 1;
    texDesc.MipLevels = 1;
    texDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    texDesc.SampleDesc.Count = 1;
    texDesc.Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;

    ComPtr<ID3D12Resource> d12Tex;
    CHECK_HR("CreateCommittedResource(11On12)", g.device->CreateCommittedResource(&defHeap, D3D12_HEAP_FLAG_NONE, &texDesc, D3D12_RESOURCE_STATE_RENDER_TARGET, nullptr, IID_PPV_ARGS(&d12Tex)));

    D3D11_RESOURCE_FLAGS d11Flags{};
    d11Flags.BindFlags = D3D11_BIND_RENDER_TARGET;
    ComPtr<ID3D11Resource> wrapped;
    CHECK_HR("CreateWrappedResource", d3d11On12->CreateWrappedResource(d12Tex.Get(), &d11Flags, D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_COPY_SOURCE, IID_PPV_ARGS(&wrapped)));

    ComPtr<ID3D11RenderTargetView> rtv;
    CHECK_HR("D3D11::CreateRenderTargetView", d3d11Dev->CreateRenderTargetView(wrapped.Get(), nullptr, &rtv));

    ID3D11Resource* resArr[] = { wrapped.Get() };
    d3d11On12->AcquireWrappedResources(resArr, 1);
    const float clearColor[4] = { 0.25f, 0.50f, 0.75f, 1.0f };
    d3d11Ctx->ClearRenderTargetView(rtv.Get(), clearColor);
    d3d11On12->ReleaseWrappedResources(resArr, 1);
    d3d11Ctx->Flush();

    D3D12_PLACED_SUBRESOURCE_FOOTPRINT fp{};
    UINT64 totalBytes = 0;
    g.device->GetCopyableFootprints(&texDesc, 0, 1, 0, &fp, nullptr, nullptr, &totalBytes);

    D3D12_HEAP_PROPERTIES rbHeap{}; rbHeap.Type = D3D12_HEAP_TYPE_READBACK;
    D3D12_RESOURCE_DESC rbDesc{};
    rbDesc.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
    rbDesc.Width = totalBytes;
    rbDesc.Height = 1;
    rbDesc.DepthOrArraySize = 1;
    rbDesc.MipLevels = 1;
    rbDesc.SampleDesc.Count = 1;
    rbDesc.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;

    ComPtr<ID3D12Resource> rb;
    CHECK_HR("CreateCommittedResource(RB 11On12)", g.device->CreateCommittedResource(&rbHeap, D3D12_HEAP_FLAG_NONE, &rbDesc, D3D12_RESOURCE_STATE_COPY_DEST, nullptr, IID_PPV_ARGS(&rb)));

    CHECK_HR("ResetAlloc(11On12)", g.alloc->Reset());
    CHECK_HR("ResetCmd(11On12)", g.cmd->Reset(g.alloc.Get(), nullptr));
    D3D12_TEXTURE_COPY_LOCATION dstLoc{};
    dstLoc.pResource = rb.Get();
    dstLoc.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT;
    dstLoc.PlacedFootprint = fp;
    D3D12_TEXTURE_COPY_LOCATION srcLoc{};
    srcLoc.pResource = d12Tex.Get();
    srcLoc.Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX;
    g.cmd->CopyTextureRegion(&dstLoc, 0, 0, 0, &srcLoc, nullptr);
    CHECK_HR("CloseCmd(11On12)", g.cmd->Close());

    ID3D12CommandList* lists[] = { g.cmd.Get() };
    g.queue->ExecuteCommandLists(1, lists);
    if (!g.FlushAndWait()) return false;

    uint8_t* ptr = nullptr;
    CHECK_HR("Map(RB 11On12)", rb->Map(0, nullptr, reinterpret_cast<void**>(&ptr)));
    const uint8_t* px = ptr + 16 * fp.Footprint.RowPitch + 16 * 4;
    int r = px[0], gr = px[1], b = px[2], a = px[3];
    rb->Unmap(0, nullptr);

    bool ok = (std::abs(r - 64) <= 2 && std::abs(gr - 128) <= 2 && std::abs(b - 191) <= 2 && a == 255);
    std::printf("TEST[d3d11on12]: %s fl=0x%X pixel=(%d,%d,%d,%d) expected=(64,128,191,255)\n",
                ok ? "PASS" : "FAIL", static_cast<unsigned>(flOut), r, gr, b, a);
    return ok;
}

static bool TestD3D9On12(GpuCtx& g) {
    HMODULE d3d9Mod = LoadLibraryW(L"d3d9.dll");
    if (!d3d9Mod) {
        std::printf("TEST[d3d9on12]: FAIL LoadLibrary(d3d9.dll) err=%lu\n", GetLastError());
        return false;
    }
    using PFN_Direct3DCreate9On12Ex = HRESULT(WINAPI*)(UINT, D3D9ON12_ARGS*, UINT, IDirect3D9Ex**);
    auto create9On12Ex = reinterpret_cast<PFN_Direct3DCreate9On12Ex>(GetProcAddress(d3d9Mod, "Direct3DCreate9On12Ex"));
    if (!create9On12Ex) {
        std::printf("TEST[d3d9on12]: SKIP Direct3DCreate9On12Ex export not found\n");
        FreeLibrary(d3d9Mod);
        return true;
    }

    D3D9ON12_ARGS args{};
    args.Enable9On12 = TRUE;
    args.pD3D12Device = g.device.Get();
    args.ppD3D12Queues[0] = g.queue.Get();
    args.NumQueues = 1;
    args.NodeMask = 0;

    ComPtr<IDirect3D9Ex> d3d9;
    HRESULT hr = create9On12Ex(D3D_SDK_VERSION, &args, 1, &d3d9);
    if (FAILED(hr)) {
        PrintHr("Direct3DCreate9On12Ex", hr);
        FreeLibrary(d3d9Mod);
        return false;
    }

    WNDCLASSW wc{};
    wc.lpfnWndProc = DefWindowProcW;
    wc.hInstance = GetModuleHandleW(nullptr);
    wc.lpszClassName = L"VdxD3D9On12HiddenWnd";
    RegisterClassW(&wc);
    HWND hwnd = CreateWindowExW(0, wc.lpszClassName, L"9On12", WS_OVERLAPPEDWINDOW, 0, 0, 64, 64, nullptr, nullptr, wc.hInstance, nullptr);

    D3DPRESENT_PARAMETERS pp{};
    pp.Windowed = TRUE;
    pp.SwapEffect = D3DSWAPEFFECT_DISCARD;
    pp.BackBufferFormat = D3DFMT_A8R8G8B8;
    pp.BackBufferWidth = 64;
    pp.BackBufferHeight = 64;
    pp.hDeviceWindow = hwnd;

    ComPtr<IDirect3DDevice9Ex> dev9;
    hr = d3d9->CreateDeviceEx(D3DADAPTER_DEFAULT, D3DDEVTYPE_HAL, hwnd, D3DCREATE_HARDWARE_VERTEXPROCESSING | D3DCREATE_MULTITHREADED, &pp, nullptr, &dev9);
    if (FAILED(hr)) {
        PrintHr("IDirect3D9Ex::CreateDeviceEx(9On12)", hr);
        if (hwnd) DestroyWindow(hwnd);
        FreeLibrary(d3d9Mod);
        return false;
    }

    ComPtr<IDirect3DSurface9> rtSurf, sysSurf;
    hr = dev9->CreateRenderTarget(64, 64, D3DFMT_A8R8G8B8, D3DMULTISAMPLE_NONE, 0, FALSE, &rtSurf, nullptr);
    if (FAILED(hr)) { PrintHr("CreateRenderTarget(9On12)", hr); DestroyWindow(hwnd); FreeLibrary(d3d9Mod); return false; }
    hr = dev9->CreateOffscreenPlainSurface(64, 64, D3DFMT_A8R8G8B8, D3DPOOL_SYSTEMMEM, &sysSurf, nullptr);
    if (FAILED(hr)) { PrintHr("CreateOffscreenPlainSurface(9On12)", hr); DestroyWindow(hwnd); FreeLibrary(d3d9Mod); return false; }

    hr = dev9->SetRenderTarget(0, rtSurf.Get());
    if (FAILED(hr)) { PrintHr("SetRenderTarget(9On12)", hr); sysSurf.Reset(); rtSurf.Reset(); dev9.Reset(); d3d9.Reset(); DestroyWindow(hwnd); FreeLibrary(d3d9Mod); return false; }
    hr = dev9->BeginScene();
    if (FAILED(hr)) { PrintHr("BeginScene(9On12)", hr); sysSurf.Reset(); rtSurf.Reset(); dev9.Reset(); d3d9.Reset(); DestroyWindow(hwnd); FreeLibrary(d3d9Mod); return false; }
    hr = dev9->Clear(0, nullptr, D3DCLEAR_TARGET, D3DCOLOR_ARGB(0xFF, 0x33, 0x66, 0x99), 1.0f, 0);
    if (FAILED(hr)) { PrintHr("Clear(9On12)", hr); sysSurf.Reset(); rtSurf.Reset(); dev9.Reset(); d3d9.Reset(); DestroyWindow(hwnd); FreeLibrary(d3d9Mod); return false; }
    hr = dev9->EndScene();
    if (FAILED(hr)) { PrintHr("EndScene(9On12)", hr); sysSurf.Reset(); rtSurf.Reset(); dev9.Reset(); d3d9.Reset(); DestroyWindow(hwnd); FreeLibrary(d3d9Mod); return false; }
    hr = dev9->GetRenderTargetData(rtSurf.Get(), sysSurf.Get());
    if (FAILED(hr)) { PrintHr("GetRenderTargetData(9On12)", hr); DestroyWindow(hwnd); FreeLibrary(d3d9Mod); return false; }

    D3DLOCKED_RECT lr{};
    hr = sysSurf->LockRect(&lr, nullptr, D3DLOCK_READONLY);
    if (FAILED(hr)) { PrintHr("LockRect(9On12)", hr); DestroyWindow(hwnd); FreeLibrary(d3d9Mod); return false; }
    uint32_t px = *reinterpret_cast<const uint32_t*>(reinterpret_cast<const uint8_t*>(lr.pBits) + 16 * lr.Pitch + 16 * 4);
    sysSurf->UnlockRect();

    sysSurf.Reset();
    rtSurf.Reset();
    dev9.Reset();
    d3d9.Reset();
    DestroyWindow(hwnd);
    FreeLibrary(d3d9Mod);

    bool ok = (px == 0xFF336699u);
    std::printf("TEST[d3d9on12]: %s pixel=0x%08X expected=0xFF336699\n", ok ? "PASS" : "FAIL", px);
    return ok;
}

int main(int argc, char** argv) {
    std::setvbuf(stdout, nullptr, _IONBF, 0);
    bool requireDxil = false;
    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--require-dxil") == 0) requireDxil = true;
    }

    GpuCtx g;
    if (!g.Init()) return 2;

    D3D_SHADER_MODEL highestSm = D3D_SHADER_MODEL_5_1;
    bool hasWave = false, hasAtomic64 = false;
    if (!TestCaps(g, highestSm, hasWave, hasAtomic64)) return 3;

    if (requireDxil && highestSm < D3D_SHADER_MODEL_6_0) {
        std::printf("FAIL: --require-dxil requested but HighestShaderModel=0x%X (< 0x60)\n", static_cast<unsigned>(highestSm));
        return 4;
    }

    bool allOk = true;
    DxcHelper dxc;
    if (highestSm >= D3D_SHADER_MODEL_6_0) {
        if (!dxc.Init()) return 5;
        allOk = TestDxilGraphics(g, dxc) && allOk;
        allOk = TestDxilWaveCompute(g, dxc) && allOk;
        allOk = TestDxilAtomic64(g, dxc, highestSm, hasAtomic64) && allOk;
    } else {
        std::printf("NOTE: HighestShaderModel=0x%X (< 6.0); skipping DXIL shader tests\n", static_cast<unsigned>(highestSm));
    }

    allOk = TestD3D11On12(g) && allOk;
    allOk = TestD3D9On12(g) && allOk;

    std::printf("PHASE4_SUITE: %s\n", allOk ? "PASS" : "FAIL");
    return allOk ? 0 : 1;
}
