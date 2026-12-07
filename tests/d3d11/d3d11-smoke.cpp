#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <d3d11.h>
#include <d3dcompiler.h>
#include <dxgi1_6.h>
#include <cstdio>
#include <cstring>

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
    default: return "HRESULT";
    }
}

static void print_hr(const char *label, HRESULT hr)
{
    std::printf("%s: 0x%08lx (%s)\n", label,
                static_cast<unsigned long>(hr), hr_name(hr));
}

template<typename T>
static void release(T *&object)
{
    if (object) {
        object->Release();
        object = nullptr;
    }
}

static LRESULT CALLBACK wnd_proc(HWND hwnd, UINT message,
                                 WPARAM wparam, LPARAM lparam)
{
    if (message == WM_DESTROY) {
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcA(hwnd, message, wparam, lparam);
}

static HWND create_test_window(HINSTANCE instance)
{
    const char *class_name = "DxvkD3D11SmokeWindow";
    WNDCLASSA window_class{};
    window_class.hInstance = instance;
    window_class.lpfnWndProc = wnd_proc;
    window_class.lpszClassName = class_name;
    window_class.hCursor = LoadCursor(nullptr, IDC_ARROW);
    if (!RegisterClassA(&window_class) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS)
        return nullptr;

    HWND hwnd = CreateWindowExA(0, class_name, "DXVK D3D11 smoke",
                               WS_OVERLAPPEDWINDOW,
                               CW_USEDEFAULT, CW_USEDEFAULT, 640, 480,
                               nullptr, nullptr, instance, nullptr);
    if (hwnd) {
        ShowWindow(hwnd, SW_SHOW);
        UpdateWindow(hwnd);
    }
    return hwnd;
}

struct Vertex {
    float x, y, z;
    float r, g, b, a;
};

static HRESULT compile_shader(const char *source, const char *entry,
                              const char *target, ID3DBlob **blob)
{
    ID3DBlob *errors = nullptr;
    HRESULT hr = D3DCompile(source, std::strlen(source) + 1, "d3d11-smoke.hlsl",
                            nullptr, nullptr, entry, target,
                            D3DCOMPILE_ENABLE_STRICTNESS, 0, blob, &errors);
    if (FAILED(hr) && errors)
        std::printf("shader error: %.*s\n", static_cast<int>(errors->GetBufferSize()),
                    static_cast<const char *>(errors->GetBufferPointer()));
    release(errors);
    return hr;
}

static bool render_frames(ID3D11Device *device, ID3D11DeviceContext *context,
                          IDXGIFactory2 *factory, HWND hwnd)
{
    DXGI_SWAP_CHAIN_DESC1 swap_desc{};
    swap_desc.Width = 640;
    swap_desc.Height = 480;
    swap_desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    swap_desc.BufferCount = 2;
    swap_desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    swap_desc.SampleDesc.Count = 1;
    swap_desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;

    IDXGISwapChain1 *swap_chain = nullptr;
    HRESULT hr = factory->CreateSwapChainForHwnd(device, hwnd, &swap_desc,
                                                  nullptr, nullptr, &swap_chain);
    print_hr("CreateSwapChainForHwnd", hr);
    if (FAILED(hr))
        return false;

    ID3D11Texture2D *back_buffer = nullptr;
    ID3D11RenderTargetView *render_target = nullptr;
    hr = swap_chain->GetBuffer(0, IID_PPV_ARGS(&back_buffer));
    print_hr("SwapChain.GetBuffer", hr);
    if (SUCCEEDED(hr))
        hr = device->CreateRenderTargetView(back_buffer, nullptr, &render_target);
    print_hr("CreateRenderTargetView", hr);
    release(back_buffer);
    if (FAILED(hr)) {
        release(swap_chain);
        return false;
    }

    static const char vertex_source[] =
        "struct VSIn { float3 pos : POSITION; float4 color : COLOR; };"
        "struct VSOut { float4 pos : SV_POSITION; float4 color : COLOR; };"
        "VSOut main(VSIn input) { VSOut output; output.pos = float4(input.pos, 1);"
        "output.color = input.color; return output; }";
    static const char pixel_source[] =
        "float4 main(float4 color : COLOR) : SV_TARGET { return color; }";

    ID3DBlob *vertex_blob = nullptr;
    ID3DBlob *pixel_blob = nullptr;
    ID3D11VertexShader *vertex_shader = nullptr;
    ID3D11PixelShader *pixel_shader = nullptr;
    ID3D11InputLayout *input_layout = nullptr;
    ID3D11Buffer *vertex_buffer = nullptr;

    hr = compile_shader(vertex_source, "main", "vs_4_0", &vertex_blob);
    print_hr("D3DCompile VS", hr);
    if (SUCCEEDED(hr))
        hr = device->CreateVertexShader(vertex_blob->GetBufferPointer(),
                                        vertex_blob->GetBufferSize(), nullptr,
                                        &vertex_shader);
    print_hr("CreateVertexShader", hr);
    if (SUCCEEDED(hr)) {
        const D3D11_INPUT_ELEMENT_DESC elements[] = {
            {"POSITION", 0, DXGI_FORMAT_R32G32B32_FLOAT, 0,
             0, D3D11_INPUT_PER_VERTEX_DATA, 0},
            {"COLOR", 0, DXGI_FORMAT_R32G32B32A32_FLOAT, 0,
             12, D3D11_INPUT_PER_VERTEX_DATA, 0},
        };
        hr = device->CreateInputLayout(elements, ARRAYSIZE(elements),
                                       vertex_blob->GetBufferPointer(),
                                       vertex_blob->GetBufferSize(), &input_layout);
    }
    print_hr("CreateInputLayout", hr);
    if (SUCCEEDED(hr))
        hr = compile_shader(pixel_source, "main", "ps_4_0", &pixel_blob);
    print_hr("D3DCompile PS", hr);
    if (SUCCEEDED(hr))
        hr = device->CreatePixelShader(pixel_blob->GetBufferPointer(),
                                       pixel_blob->GetBufferSize(), nullptr,
                                       &pixel_shader);
    print_hr("CreatePixelShader", hr);

    const Vertex vertices[] = {
        { 0.0f,  0.6f, 0.0f, 1.0f, 0.1f, 0.1f, 1.0f},
        { 0.6f, -0.6f, 0.0f, 0.1f, 1.0f, 0.1f, 1.0f},
        {-0.6f, -0.6f, 0.0f, 0.1f, 0.1f, 1.0f, 1.0f},
    };
    if (SUCCEEDED(hr)) {
        D3D11_BUFFER_DESC buffer_desc{};
        buffer_desc.ByteWidth = sizeof(vertices);
        buffer_desc.Usage = D3D11_USAGE_DEFAULT;
        buffer_desc.BindFlags = D3D11_BIND_VERTEX_BUFFER;
        D3D11_SUBRESOURCE_DATA initial_data{};
        initial_data.pSysMem = vertices;
        hr = device->CreateBuffer(&buffer_desc, &initial_data, &vertex_buffer);
    }
    print_hr("CreateVertexBuffer", hr);

    bool ok = SUCCEEDED(hr);
    if (ok) {
        const UINT stride = sizeof(Vertex);
        const UINT offset = 0;
        D3D11_VIEWPORT viewport{};
        viewport.Width = 640.0f;
        viewport.Height = 480.0f;
        viewport.MaxDepth = 1.0f;
        context->OMSetRenderTargets(1, &render_target, nullptr);
        context->RSSetViewports(1, &viewport);
        context->IASetInputLayout(input_layout);
        context->IASetVertexBuffers(0, 1, &vertex_buffer, &stride, &offset);
        context->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        context->VSSetShader(vertex_shader, nullptr, 0);
        context->PSSetShader(pixel_shader, nullptr, 0);

        for (int frame = 0; frame < 3; ++frame) {
            const float clear[] = {0.04f, 0.04f, 0.08f, 1.0f};
            context->ClearRenderTargetView(render_target, clear);
            context->Draw(3, 0);
            hr = swap_chain->Present(1, 0);
            std::printf("Present[%d]: 0x%08lx (%s)\n", frame,
                        static_cast<unsigned long>(hr), hr_name(hr));
            if (FAILED(hr)) {
                ok = false;
                break;
            }
            MSG message{};
            while (PeekMessageA(&message, nullptr, 0, 0, PM_REMOVE)) {
                if (message.message == WM_QUIT)
                    ok = false;
                TranslateMessage(&message);
                DispatchMessageA(&message);
            }
            Sleep(50);
        }
    }

    if (ok) {
        context->OMSetRenderTargets(0, nullptr, nullptr);
        release(render_target);
        hr = swap_chain->ResizeBuffers(0, 800, 600, DXGI_FORMAT_UNKNOWN, 0);
        print_hr("ResizeBuffers", hr);
        if (SUCCEEDED(hr)) {
            hr = swap_chain->GetBuffer(0, IID_PPV_ARGS(&back_buffer));
            print_hr("Resize.GetBuffer", hr);
        }
        if (SUCCEEDED(hr))
            hr = device->CreateRenderTargetView(back_buffer, nullptr, &render_target);
        print_hr("Resize.CreateRenderTargetView", hr);
        release(back_buffer);
        if (SUCCEEDED(hr)) {
            D3D11_VIEWPORT viewport{};
            viewport.Width = 800.0f;
            viewport.Height = 600.0f;
            viewport.MaxDepth = 1.0f;
            context->OMSetRenderTargets(1, &render_target, nullptr);
            context->RSSetViewports(1, &viewport);
            const float clear[] = {0.08f, 0.04f, 0.04f, 1.0f};
            context->ClearRenderTargetView(render_target, clear);
            context->Draw(3, 0);
            hr = swap_chain->Present(1, 0);
            print_hr("Present[resize]", hr);
            ok = SUCCEEDED(hr);
        } else {
            ok = false;
        }
    }

    release(vertex_buffer);
    release(input_layout);
    release(pixel_shader);
    release(vertex_shader);
    release(pixel_blob);
    release(vertex_blob);
    release(render_target);
    release(swap_chain);
    return ok;
}

int main()
{
    std::puts("display devices:");
    for (DWORD index = 0;; ++index) {
        DISPLAY_DEVICEA display{};
        display.cb = sizeof(display);
        if (!EnumDisplayDevicesA(nullptr, index, &display, 0))
            break;
        std::printf("  [%lu] name=%s flags=0x%08lx id=%s description=%s\n",
                    static_cast<unsigned long>(index), display.DeviceName,
                    static_cast<unsigned long>(display.StateFlags),
                    display.DeviceID, display.DeviceString);
    }

    IDXGIFactory1 *factory = nullptr;
    HRESULT hr = CreateDXGIFactory1(IID_PPV_ARGS(&factory));
    print_hr("CreateDXGIFactory1", hr);
    if (FAILED(hr))
        return 2;

    IDXGIFactory2 *factory2 = nullptr;
    hr = factory->QueryInterface(IID_PPV_ARGS(&factory2));
    print_hr("Factory.QueryInterface(IDXGIFactory2)", hr);
    if (FAILED(hr)) {
        release(factory);
        return 2;
    }

    const D3D_FEATURE_LEVEL levels[] = {
        D3D_FEATURE_LEVEL_11_1,
        D3D_FEATURE_LEVEL_11_0,
        D3D_FEATURE_LEVEL_10_1,
        D3D_FEATURE_LEVEL_10_0,
    };
    bool tested = false;
    for (UINT index = 0;; ++index) {
        IDXGIAdapter1 *adapter = nullptr;
        hr = factory->EnumAdapters1(index, &adapter);
        if (hr == DXGI_ERROR_NOT_FOUND)
            break;
        if (FAILED(hr)) {
            print_hr("EnumAdapters1", hr);
            break;
        }

        DXGI_ADAPTER_DESC1 desc{};
        adapter->GetDesc1(&desc);
        std::printf("adapter[%u]: vendor=0x%04lx device=0x%04lx flags=0x%08lx name_first=0x%04x\n",
                    index, static_cast<unsigned long>(desc.VendorId),
                    static_cast<unsigned long>(desc.DeviceId),
                    static_cast<unsigned long>(desc.Flags),
                    static_cast<unsigned>(desc.Description[0]));

        ID3D11Device *device = nullptr;
        ID3D11DeviceContext *context = nullptr;
        D3D_FEATURE_LEVEL chosen = {};
        hr = D3D11CreateDevice(adapter, D3D_DRIVER_TYPE_UNKNOWN, nullptr, 0,
                               levels, ARRAYSIZE(levels), D3D11_SDK_VERSION,
                               &device, &chosen, &context);
        std::printf("  D3D11CreateDevice: 0x%08lx (%s), feature_level=0x%04x\n",
                    static_cast<unsigned long>(hr), hr_name(hr),
                    static_cast<unsigned>(chosen));
        if (SUCCEEDED(hr) && desc.VendorId == 0x1af4 && desc.DeviceId == 0x1050) {
            tested = true;
            D3D11_TEXTURE2D_DESC texture_desc{};
            texture_desc.Width = 16;
            texture_desc.Height = 16;
            texture_desc.MipLevels = 1;
            texture_desc.ArraySize = 1;
            texture_desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
            texture_desc.SampleDesc.Count = 1;
            texture_desc.Usage = D3D11_USAGE_DEFAULT;
            texture_desc.BindFlags = D3D11_BIND_RENDER_TARGET;
            ID3D11Texture2D *texture = nullptr;
            HRESULT texture_hr = device->CreateTexture2D(&texture_desc, nullptr, &texture);
            print_hr("  CreateTexture2D", texture_hr);
            release(texture);
            if (SUCCEEDED(texture_hr)) {
                HINSTANCE instance = GetModuleHandleA(nullptr);
                HWND hwnd = create_test_window(instance);
                if (!hwnd) {
                    std::puts("CreateWindow failed");
                    tested = false;
                } else {
                    tested = render_frames(device, context, factory2, hwnd);
                    DestroyWindow(hwnd);
                }
            } else {
                tested = false;
            }
        }
        release(context);
        release(device);
        release(adapter);
        if (tested)
            break;
    }

    release(factory2);
    release(factory);
    std::printf("D3D11 x64 Draw/Present smoke: %s\n", tested ? "PASS" : "FAIL");
    return tested ? 0 : 1;
}
