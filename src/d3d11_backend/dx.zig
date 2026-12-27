//! D3D11 / DXGI 最小 COM 绑定（只声明 M0 用到的方法，虚表槽位顺序与 mingw d3d11.h / dxgi.h 一致）
//! 未使用槽位仅作占位（类型 *const anyopaque），我们从不索引它们。
const std = @import("std");

pub const HWND = ?*anyopaque;

pub const HRESULT = i32;
pub const S_OK: HRESULT = 0;

/// 设备丢失相关的 HRESULT（DXGI）。Present 返回这几个值之一就说明设备已经不可用，
/// 继续画下去只会一直失败 —— 唯一的出路是整条管线重建。
pub const DXGI_ERROR_DEVICE_REMOVED: HRESULT = @bitCast(@as(u32, 0x887A0005));
pub const DXGI_ERROR_DEVICE_RESET: HRESULT = @bitCast(@as(u32, 0x887A0007));
pub const DXGI_ERROR_DEVICE_HUNG: HRESULT = @bitCast(@as(u32, 0x887A0006));
pub const DXGI_ERROR_DRIVER_INTERNAL_ERROR: HRESULT = @bitCast(@as(u32, 0x887A0020));

pub inline fn succeeded(hr: HRESULT) bool {
    return hr >= 0;
}

/// 这个 HRESULT 是不是"设备没了"（而不是"这次调用参数不对"之类的局部错误）。
pub inline fn deviceLostHr(hr: HRESULT) bool {
    return hr == DXGI_ERROR_DEVICE_REMOVED or hr == DXGI_ERROR_DEVICE_RESET or
        hr == DXGI_ERROR_DEVICE_HUNG or hr == DXGI_ERROR_DRIVER_INTERNAL_ERROR;
}

pub const Guid = extern struct {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [8]u8,
};

/// IDXGISwapChain3（GetCurrentBackBufferIndex 住在槽位 36）。留作布局说明：
/// 这台 AMD 老驱动的 GetCurrentBackBufferIndex 恒回 0，所以渲染路径不再问它（坑 48）。
pub const IID_IDXGISwapChain3 = Guid{
    .data1 = 0x94d99bdb,
    .data2 = 0xf1f8,
    .data3 = 0x4ab0,
    .data4 = .{ 0xb2, 0x36, 0x7d, 0xa0, 0x17, 0x0e, 0xda, 0xb1 },
};

pub const IID_ID3D11Texture2D = Guid{
    .data1 = 0x6f15aaf2,
    .data2 = 0xd208,
    .data3 = 0x4e89,
    .data4 = .{ 0x9a, 0xb4, 0x48, 0x95, 0x35, 0xd3, 0x4f, 0x9c },
};

pub const IID_IDXGIFactory2 = Guid{
    .data1 = 0x50c83a1c,
    .data2 = 0xe072,
    .data3 = 0x4c48,
    .data4 = .{ 0x87, 0xb0, 0x36, 0x30, 0xfa, 0x36, 0xa6, 0xd0 },
};

// ---- 常量 ----------------------------------------------------------------
pub const D3D11_SDK_VERSION: u32 = 7;
pub const D3D_DRIVER_TYPE_HARDWARE: u32 = 1;
pub const D3D_DRIVER_TYPE_WARP: u32 = 5;
pub const D3D_FEATURE_LEVEL_10_0: u32 = 0xa000;
pub const D3D_FEATURE_LEVEL_11_0: u32 = 0xb000;
pub const DXGI_FORMAT_R8G8B8A8_UNORM: u32 = 28;
pub const DXGI_FORMAT_R8G8B8A8_UNORM_SRGB: u32 = 29;
pub const DXGI_FORMAT_B8G8R8A8_UNORM: u32 = 87;
pub const DXGI_FORMAT_B8G8R8A8_UNORM_SRGB: u32 = 91;
pub const DXGI_USAGE_RENDER_TARGET_OUTPUT: u32 = 0x20;
pub const DXGI_SWAP_EFFECT_DISCARD: u32 = 0;
/// flip 顺序模型：Present 后**保留**缓冲内容，局部（脏区）呈现才成立
pub const DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL: u32 = 3;
pub const DXGI_SWAP_EFFECT_FLIP_DISCARD: u32 = 4;
pub const DXGI_SCALING_STRETCH: u32 = 0;
/// 不让 DXGI 拉伸：缓冲只按它自己的尺寸呈现。窗口尺寸和缓冲尺寸不一致时会露出拉伸痕迹，
/// 所以 resize 必须及时跟上（我们本来就在 WM_SIZE 里 ResizeBuffers）
pub const DXGI_SCALING_NONE: u32 = 1;
pub const DXGI_ALPHA_MODE_IGNORE: u32 = 3;
pub const D3D11_USAGE_DEFAULT: u32 = 0;
pub const D3D11_USAGE_IMMUTABLE: u32 = 1;
pub const D3D11_USAGE_DYNAMIC: u32 = 2;
pub const D3D11_BIND_VERTEX_BUFFER: u32 = 0x1;
pub const D3D11_CPU_ACCESS_WRITE: u32 = 0x10000;
pub const D3D11_INPUT_PER_VERTEX_DATA: u32 = 0;
pub const DXGI_FORMAT_R32G32_FLOAT: u32 = 16;
pub const DXGI_FORMAT_R32G32B32A32_FLOAT: u32 = 2;
pub const D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST: u32 = 4;

// ---- M1 用到的常量 -----------------------------------------------------
pub const D3D11_BIND_SHADER_RESOURCE: u32 = 0x8;
pub const D3D11_BIND_RENDER_TARGET: u32 = 0x20;
pub const D3D11_FILTER_MIN_MAG_MIP_LINEAR: u32 = 0x15;
pub const D3D11_TEXTURE_ADDRESS_CLAMP: u32 = 3;
pub const D3D11_BLEND_ZERO: u32 = 1;
pub const D3D11_BLEND_ONE: u32 = 2;
pub const D3D11_BLEND_SRC_ALPHA: u32 = 5;
pub const D3D11_BLEND_INV_SRC_ALPHA: u32 = 6;
/// 双源混合（Dual-source blending）：第二个像素着色器输出（SV_Target1）当混合因子。
/// 取值按 D3D11_BLEND 枚举：ZERO=1 ONE=2 SRC_COLOR=3 INV_SRC_COLOR=4 … BLEND_FACTOR=14 INV_BLEND_FACTOR=15、
/// SRC1_COLOR=16、INV_SRC1_COLOR=17。14/15 是"混合常量"那一对，不是第二输出的：拿错相当于把因子取成
/// BlendFactor 数组（没设置时读 1），结果是整块刷成墨色 —— 这条实测踩过（黑墨白底被画成全黑）。
pub const D3D11_BLEND_SRC1_COLOR: u32 = 16;
pub const D3D11_BLEND_INV_SRC1_COLOR: u32 = 17;
/// 只有 ClearType 3x1 用它：逐通道覆盖率需要 `out = ink*cov + dst*(1-cov)`，
/// 而单通道 alpha 混合表达不了"每个通道各自的 1-cov"。
pub const D3D11_BLEND_OP_ADD: u32 = 1;
pub const D3D11_COMPARISON_ALWAYS: u32 = 8;
pub const D3D11_MAP_WRITE_DISCARD: u32 = 4;
/// 读回（staging texture）：启动自检用它把后缓冲的几个像素拿回来对账
pub const D3D11_USAGE_STAGING: u32 = 3;
pub const D3D11_CPU_ACCESS_READ: u32 = 0x20000;
pub const D3D11_MAP_READ: u32 = 1;
pub const D3D11_COLOR_WRITE_ENABLE_ALL: u32 = 0x0F;

// ---- 结构体 -------------------------------------------------------------
pub const ModeDesc = extern struct {
    width: u32,
    height: u32,
    refresh_num: u32,
    refresh_den: u32,
    format: u32,
    scanline_ordering: u32,
    scaling: u32,
};

pub const SampleDesc = extern struct {
    count: u32,
    quality: u32,
};

pub const SwapChainDesc = extern struct {
    buffer_desc: ModeDesc,
    sample_desc: SampleDesc,
    buffer_usage: u32,
    buffer_count: u32,
    output_window: HWND,
    windowed: i32,
    swap_effect: u32,
    flags: u32,
};

/// DXGI_SWAP_CHAIN_DESC1（dxgi1_2.h，flip 模型专用，注意末尾多了 AlphaMode）
pub const SwapChainDesc1 = extern struct {
    width: u32,
    height: u32,
    format: u32,
    stereo: i32,
    sample_count: u32,
    sample_quality: u32,
    buffer_usage: u32,
    buffer_count: u32,
    scaling: u32,
    swap_effect: u32,
    alpha_mode: u32,
    flags: u32,
};

pub const Viewport = extern struct {
    top_left_x: f32,
    top_left_y: f32,
    width: f32,
    height: f32,
    min_depth: f32,
    max_depth: f32,
};

pub const ScissorRect = extern struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
};

pub const BufferDesc = extern struct {
    byte_width: u32,
    usage: u32,
    bind_flags: u32,
    cpu_access_flags: u32,
    misc_flags: u32,
    structure_byte_stride: u32,
};

pub const SubresourceData = extern struct {
    sys_mem: ?*const anyopaque,
    sys_mem_pitch: u32,
    sys_mem_slice_pitch: u32,
};

pub const MappedSubresource = extern struct {
    data: ?*anyopaque,
    row_pitch: u32,
    depth_pitch: u32,
};

pub const Box = extern struct {
    left: u32,
    top: u32,
    front: u32,
    right: u32,
    bottom: u32,
    back: u32,
};

pub const Texture2DDesc = extern struct {
    width: u32,
    height: u32,
    mip_levels: u32,
    array_size: u32,
    format: u32,
    sample_count: u32,
    sample_quality: u32,
    usage: u32,
    bind_flags: u32,
    cpu_access_flags: u32,
    misc_flags: u32,
};

pub const SamplerDesc = extern struct {
    filter: u32,
    address_u: u32,
    address_v: u32,
    address_w: u32,
    mip_lod_bias: f32,
    max_anisotropy: u32,
    comparison_func: u32,
    border_color: [4]f32,
    min_lod: f32,
    max_lod: f32,
};

pub const RenderTargetBlendDesc = extern struct {
    blend_enable: i32,
    src_blend: u32,
    dest_blend: u32,
    blend_op: u32,
    src_blend_alpha: u32,
    dest_blend_alpha: u32,
    blend_op_alpha: u32,
    render_target_write_mask: u8,
    _pad: [3]u8 = .{ 0, 0, 0 },
};

pub const BlendDesc = extern struct {
    alpha_to_coverage_enable: i32,
    independent_blend_enable: i32,
    render_target: [8]RenderTargetBlendDesc,
};

pub const InputElementDesc = extern struct {
    semantic_name: [*:0]const u8,
    semantic_index: u32,
    format: u32,
    input_slot: u32,
    aligned_byte_offset: u32,
    input_slot_class: u32,
    instance_data_step_rate: u32,
};

pub const RasterizerDesc = extern struct {
    fill_mode: u32,
    cull_mode: u32,
    front_counter_clockwise: i32,
    depth_bias: i32,
    depth_bias_clamp: f32,
    slope_scaled_depth_bias: f32,
    depth_clip_enable: i32,
    scissor_enable: i32,
    multisample_enable: i32,
    antialiased_line_enable: i32,
};

pub const FILL_SOLID: u32 = 3;
pub const CULL_NONE: u32 = 1;

// ---- 接口 ---------------------------------------------------------
pub const Blob = extern struct {
    vtbl: *const Vtbl,
    pub const Vtbl = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*Blob) callconv(.winapi) u32,
        GetBufferPointer: *const fn (*Blob) callconv(.winapi) *anyopaque,
        GetBufferSize: *const fn (*Blob) callconv(.winapi) usize,
    };
    pub fn ptr(self: *Blob) *anyopaque {
        return self.vtbl.GetBufferPointer(self);
    }
    pub fn len(self: *Blob) usize {
        return self.vtbl.GetBufferSize(self);
    }
    pub fn release(self: *Blob) void {
        _ = self.vtbl.Release(self);
    }
};

pub const Buffer = extern struct { vtbl: *const *const anyopaque };
pub const RasterizerState = extern struct { vtbl: *const *const anyopaque };
pub const Texture2D = extern struct { vtbl: *const *const anyopaque };
pub const ShaderResourceView = extern struct { vtbl: *const *const anyopaque };
pub const SamplerState = extern struct { vtbl: *const *const anyopaque };
pub const BlendState = extern struct { vtbl: *const *const anyopaque };
pub const VertexShader = extern struct { vtbl: *const *const anyopaque };
pub const PixelShader = extern struct { vtbl: *const *const anyopaque };
pub const InputLayout = extern struct { vtbl: *const *const anyopaque };
pub const RenderTargetView = extern struct {
    vtbl: *const Vtbl,
    pub const Vtbl = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*RenderTargetView) callconv(.winapi) u32,
        GetDevice: *const anyopaque,
        GetPrivateData: *const anyopaque,
        SetPrivateData: *const anyopaque,
        SetPrivateDataInterface: *const anyopaque,
        GetResource: *const anyopaque,
        GetDesc: *const anyopaque,
    };
    pub fn release(self: *RenderTargetView) void {
        _ = self.vtbl.Release(self);
    }
};

/// IDXGISwapChain3（槽位 0..39；我们只用到 8 Present / 9 GetBuffer / 13 ResizeBuffers / 36 GetCurrentBackBufferIndex）
/// 槽位按 dxgi1_4.h 的 IDXGISwapChain3Vtbl 数：IUnknown 3 个 + IDXGIObject 4 个 + IDXGIDeviceSubObject 1 个
/// + IDXGISwapChain 10 个(8..17) + IDXGISwapChain1 11 个(18..28) + IDXGISwapChain2 7 个(29..35)
/// + IDXGISwapChain3 的 GetCurrentBackBufferIndex(36)。CreateSwapChainForHwnd 拿到的是 IDXGISwapChain1，
/// 但 Win10 下 QI 到 3 一定成立，vtable 前缀完全一致，直接按 3 的布局调用是安全的。
pub const SwapChain = extern struct {
    vtbl: *const Vtbl,
    pub const Vtbl = extern struct {
        QueryInterface: *const fn (*SwapChain, *const Guid, *?*anyopaque) callconv(.winapi) HRESULT, // 0
        AddRef: *const anyopaque, // 1
        Release: *const fn (*SwapChain) callconv(.winapi) u32, // 2
        SetPrivateData: *const anyopaque, // 3
        SetPrivateDataInterface: *const anyopaque, // 4
        GetPrivateData: *const anyopaque, // 5
        GetParent: *const anyopaque, // 6
        GetDevice: *const anyopaque, // 7
        Present: *const fn (*SwapChain, u32, u32) callconv(.winapi) HRESULT, // 8
        GetBuffer: *const fn (*SwapChain, u32, *const Guid, *?*anyopaque) callconv(.winapi) HRESULT, // 9
        SetFullscreenState: *const anyopaque, // 10
        GetFullscreenState: *const anyopaque, // 11
        GetDesc: *const anyopaque, // 12
        ResizeBuffers: *const fn (*SwapChain, u32, u32, u32, u32, u32) callconv(.winapi) HRESULT, // 13
        p14: *const anyopaque, // 14 ResizeTarget
        p15: *const anyopaque, // 15 GetContainingOutput
        p16: *const anyopaque, // 16 GetFrameStatistics
        p17: *const fn (*SwapChain, *u32) callconv(.winapi) HRESULT, // 17 GetLastPresentCount
        p18: *const anyopaque, // 18 GetDesc1
        p19: *const anyopaque, // 19 GetFullscreenDesc
        p20: *const anyopaque, // 20 GetHwnd
        p21: *const anyopaque, // 21 GetCoreWindow
        p22: *const anyopaque, // 22 Present1
        p23: *const anyopaque, // 23 IsTemporaryMonoSupported
        p24: *const anyopaque, // 24 GetRestrictToOutput
        p25: *const anyopaque, // 25 SetBackgroundColor
        p26: *const anyopaque, // 26 GetBackgroundColor
        p27: *const anyopaque, // 27 SetRotation
        p28: *const anyopaque, // 28 GetRotation
        p29: *const anyopaque, // 29 SetSourceSize
        p30: *const anyopaque, // 30 GetSourceSize
        p31: *const anyopaque, // 31 SetMaximumFrameLatency
        p32: *const anyopaque, // 32 GetMaximumFrameLatency
        p33: *const anyopaque, // 33 GetFrameLatencyWaitableObject
        p34: *const anyopaque, // 34 SetMatrixTransform
        p35: *const anyopaque, // 35 GetMatrixTransform
        GetCurrentBackBufferIndex: *const anyopaque, // 36（这台机器的驱动不靠谱，别用）
    };
    pub fn release(self: *SwapChain) void {
        _ = self.vtbl.Release(self);
    }
    /// DXGI 自己数的"Present 成功过几次"。注意它只证明 Present 被调用且排队，
    /// **不证明画面内容对**（#41 那次 presents 一路递增、画面照样是黑的）。
    /// 用在启动自检里挡"Present 没被调用 / 调用失败 / 帧被吞"这一类问题（坑 52）。
    pub fn lastPresentCount(self: *SwapChain) u32 {
        var n: u32 = 0;
        _ = self.vtbl.p17(self, &n);
        return n;
    }
};

/// IDXGIFactory2（只用到槽位 15 CreateSwapChainForHwnd；前 15 个按 dxgi1_2.h 顺序占位）
pub const Factory2 = extern struct {
    vtbl: *const Vtbl,
    pub const Vtbl = extern struct {
        QueryInterface: *const anyopaque, // 0
        AddRef: *const anyopaque, // 1
        Release: *const fn (*Factory2) callconv(.winapi) u32, // 2
        SetPrivateData: *const anyopaque, // 3
        SetPrivateDataInterface: *const anyopaque, // 4
        GetPrivateData: *const anyopaque, // 5
        GetParent: *const anyopaque, // 6
        EnumAdapters: *const anyopaque, // 7
        MakeWindowAssociation: *const anyopaque, // 8
        GetWindowAssociation: *const anyopaque, // 9
        CreateSwapChain: *const anyopaque, // 10
        CreateSoftwareAdapter: *const anyopaque, // 11
        EnumAdapters1: *const anyopaque, // 12
        IsCurrent: *const anyopaque, // 13
        IsWindowedStereoEnabled: *const anyopaque, // 14
        CreateSwapChainForHwnd: *const fn (*Factory2, *anyopaque, HWND, *const SwapChainDesc1, ?*const anyopaque, ?*anyopaque, *?*SwapChain) callconv(.winapi) HRESULT, // 15
    };
    pub fn release(self: *Factory2) void {
        _ = self.vtbl.Release(self);
    }
};

/// ID3D11Device（槽位 0..40）
pub const Device = extern struct {
    vtbl: *const Vtbl,
    pub const Vtbl = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*Device) callconv(.winapi) u32,
        CreateBuffer: *const fn (*Device, *const BufferDesc, ?*const SubresourceData, *?*Buffer) callconv(.winapi) HRESULT, // 3
        CreateTexture1D: *const anyopaque,
        CreateTexture2D: *const fn (*Device, *const Texture2DDesc, ?*const SubresourceData, *?*Texture2D) callconv(.winapi) HRESULT, // 5
        CreateTexture3D: *const anyopaque,
        CreateShaderResourceView: *const fn (*Device, ?*anyopaque, ?*const anyopaque, *?*ShaderResourceView) callconv(.winapi) HRESULT, // 7
        CreateUnorderedAccessView: *const anyopaque,
        CreateRenderTargetView: *const fn (*Device, ?*anyopaque, ?*const anyopaque, *?*RenderTargetView) callconv(.winapi) HRESULT, // 9
        CreateDepthStencilView: *const anyopaque,
        CreateInputLayout: *const fn (*Device, [*]const InputElementDesc, u32, *const anyopaque, usize, *?*InputLayout) callconv(.winapi) HRESULT, // 11
        CreateVertexShader: *const fn (*Device, *const anyopaque, usize, ?*anyopaque, *?*VertexShader) callconv(.winapi) HRESULT, // 12
        CreateGeometryShader: *const anyopaque,
        CreateGeometryShaderWithStreamOutput: *const anyopaque,
        CreatePixelShader: *const fn (*Device, *const anyopaque, usize, ?*anyopaque, *?*PixelShader) callconv(.winapi) HRESULT, // 15
        CreateHullShader: *const anyopaque,
        CreateDomainShader: *const anyopaque,
        CreateComputeShader: *const anyopaque,
        CreateClassLinkage: *const anyopaque,
        CreateBlendState: *const fn (*Device, *const BlendDesc, *?*BlendState) callconv(.winapi) HRESULT, // 20
        CreateDepthStencilState: *const anyopaque,
        CreateRasterizerState: *const fn (*Device, *const RasterizerDesc, *?*RasterizerState) callconv(.winapi) HRESULT, // 22
        CreateSamplerState: *const fn (*Device, *const SamplerDesc, *?*SamplerState) callconv(.winapi) HRESULT, // 23
        CreateQuery: *const anyopaque,
        CreatePredicate: *const anyopaque,
        CreateCounter: *const anyopaque,
        CreateDeferredContext: *const anyopaque,
        OpenSharedResource: *const anyopaque,
        CheckFormatSupport: *const anyopaque,
        CheckMultisampleQualityLevels: *const anyopaque,
        CheckCounterInfo: *const anyopaque,
        CheckCounter: *const anyopaque,
        CheckFeatureSupport: *const anyopaque,
        GetPrivateData: *const anyopaque,
        SetPrivateData: *const anyopaque,
        SetPrivateDataInterface: *const anyopaque,
        GetFeatureLevel: *const anyopaque,
        GetCreationFlags: *const anyopaque,
        GetDeviceRemovedReason: *const fn (*Device) callconv(.winapi) HRESULT, // 39
        GetImmediateContext: *const fn (*Device, *?*Context) callconv(.winapi) void, // 40
    };
    pub fn release(self: *Device) void {
        _ = self.vtbl.Release(self);
    }
};

/// ID3D11DeviceContext（槽位 0..50）
pub const Context = extern struct {
    vtbl: *const Vtbl,
    pub const Vtbl = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*Context) callconv(.winapi) u32,
        GetDevice: *const anyopaque,
        GetPrivateData: *const anyopaque,
        SetPrivateData: *const anyopaque,
        SetPrivateDataInterface: *const anyopaque,
        VSSetConstantBuffers: *const anyopaque, // 7
        PSSetShaderResources: *const fn (*Context, u32, u32, *const ?*ShaderResourceView) callconv(.winapi) void, // 8
        PSSetShader: *const fn (*Context, ?*PixelShader, ?*const ?*anyopaque, u32) callconv(.winapi) void, // 9
        PSSetSamplers: *const fn (*Context, u32, u32, *const ?*SamplerState) callconv(.winapi) void, // 10
        VSSetShader: *const fn (*Context, ?*VertexShader, ?*const ?*anyopaque, u32) callconv(.winapi) void, // 11
        DrawIndexed: *const anyopaque,
        Draw: *const fn (*Context, u32, u32) callconv(.winapi) void, // 13
        Map: *const fn (*Context, *anyopaque, u32, u32, u32, *MappedSubresource) callconv(.winapi) HRESULT, // 14
        UnMap: *const fn (*Context, *anyopaque, u32) callconv(.winapi) void, // 15 Unmap
        PSSetConstantBuffers: *const anyopaque,
        IASetInputLayout: *const fn (*Context, ?*InputLayout) callconv(.winapi) void, // 17
        IASetVertexBuffers: *const fn (*Context, u32, u32, *const ?*Buffer, *const u32, *const u32) callconv(.winapi) void, // 18
        IASetIndexBuffer: *const anyopaque,
        DrawIndexedInstanced: *const anyopaque,
        DrawInstanced: *const anyopaque,
        GSSetConstantBuffers: *const anyopaque,
        GSSetShader: *const anyopaque,
        IASetPrimitiveTopology: *const fn (*Context, u32) callconv(.winapi) void, // 24
        VSSetShaderResources: *const anyopaque,
        VSSetSamplers: *const anyopaque,
        Begin: *const anyopaque,
        End: *const anyopaque,
        GetData: *const anyopaque,
        SetPredication: *const anyopaque,
        GSSetShaderResources: *const anyopaque,
        GSSetSamplers: *const anyopaque,
        OMSetRenderTargets: *const fn (*Context, u32, ?*const ?*RenderTargetView, ?*anyopaque) callconv(.winapi) void, // 33
        OMSetRenderTargetsAndUnorderedAccessViews: *const anyopaque,
        OMSetBlendState: *const fn (*Context, ?*BlendState, ?*const [4]f32, u32) callconv(.winapi) void, // 35
        OMSetDepthStencilState: *const anyopaque,
        SOSetTargets: *const anyopaque,
        DrawAuto: *const anyopaque,
        DrawIndexedInstancedIndirect: *const anyopaque,
        DrawInstancedIndirect: *const anyopaque,
        Dispatch: *const anyopaque,
        DispatchIndirect: *const anyopaque,
        RSSetState: *const fn (*Context, ?*RasterizerState) callconv(.winapi) void, // 43
        RSSetViewports: *const fn (*Context, u32, *const Viewport) callconv(.winapi) void, // 44
        RSSetScissorRects: *const fn (*Context, u32, *const ScissorRect) callconv(.winapi) void, // 45
        /// dst, dst_sub, dst_x, dst_y, dst_z, src, src_sub, src_box
        CopySubresourceRegion: *const fn (*Context, *anyopaque, u32, u32, u32, u32, *anyopaque, u32, ?*const anyopaque) callconv(.winapi) void, // 46
        CopyResource: *const fn (*Context, *anyopaque, *anyopaque) callconv(.winapi) void, // 47
        UpdateSubresource: *const fn (*Context, *anyopaque, u32, ?*const anyopaque, *const anyopaque, u32, u32) callconv(.winapi) void, // 48
        CopyStructureCount: *const anyopaque,
        ClearRenderTargetView: *const fn (*Context, *RenderTargetView, *const [4]f32) callconv(.winapi) void, // 50
    };
    pub fn release(self: *Context) void {
        _ = self.vtbl.Release(self);
    }
};

// ---- DLL 入口 ---------------------------------------------------------
pub extern "d3d11" fn D3D11CreateDeviceAndSwapChain(
    adapter: ?*anyopaque,
    driver_type: u32,
    software: ?*anyopaque,
    flags: u32,
    feature_levels: ?[*]const u32,
    num_feature_levels: u32,
    sdk_version: u32,
    swap_chain_desc: *const SwapChainDesc,
    out_swap_chain: *?*SwapChain,
    out_device: *?*Device,
    out_feature_level: ?*u32,
    out_context: *?*Context,
) callconv(.winapi) HRESULT;

pub extern "d3d11" fn D3D11CreateDevice(
    adapter: ?*anyopaque,
    driver_type: u32,
    software: ?*anyopaque,
    flags: u32,
    feature_levels: ?[*]const u32,
    num_feature_levels: u32,
    sdk_version: u32,
    out_device: *?*Device,
    out_feature_level: ?*u32,
    out_context: *?*Context,
) callconv(.winapi) HRESULT;

/// DXGI 1.2 工厂创建入口（dxgi.dll 直接导出，不需要 COM 激活）
pub extern "dxgi" fn CreateDXGIFactory2(
    flags: u32,
    riid: *const Guid,
    out: *?*anyopaque,
) callconv(.winapi) HRESULT;

pub extern "d3dcompiler_47" fn D3DCompile(
    src_data: *const anyopaque,
    src_size: usize,
    src_name: ?[*:0]const u8,
    defines: ?*const anyopaque,
    include: ?*anyopaque,
    entrypoint: [*:0]const u8,
    target: [*:0]const u8,
    flags1: u32,
    flags2: u32,
    out_code: *?*Blob,
    out_error: *?*Blob,
) callconv(.winapi) HRESULT;

pub const compile_flags_strict: u32 = 0x2000; // D3DCOMPILE_ENFORCE_STRICTNESS

/// 通用 IUnknown::Release（用于只当作句柄持有的 COM 对象，如顶点缓冲 / 着色器 / 纹理）
pub fn releaseUnknown(obj: *anyopaque) void {
    const vtbl: *const *const IUnknownVtbl = @ptrCast(@alignCast(obj));
    _ = vtbl.*.Release(obj);
}

const IUnknownVtbl = extern struct {
    QueryInterface: *const anyopaque,
    AddRef: *const anyopaque,
    Release: *const fn (*anyopaque) callconv(.winapi) u32,
};

pub fn compileBlob(src: []const u8, entry: [*:0]const u8, profile: [*:0]const u8, flags: u32) ?*Blob {
    var code: ?*Blob = null;
    var err: ?*Blob = null;
    const hr = D3DCompile(src.ptr, src.len, null, null, null, entry, profile, flags, 0, &code, &err);
    if (!succeeded(hr) or code == null) {
        if (err) |e| {
            std.debug.print("shader compile failed: {s}\n", .{@as([*:0]const u8, @ptrCast(e.ptr()))});
            e.release();
        }
        if (code) |c| c.release();
        return null;
    }
    if (err) |e| e.release();
    return code;
}

pub const DXGI_FORMAT_R32_FLOAT: u32 = 41;
