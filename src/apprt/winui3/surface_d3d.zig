//! Minimal D3D11/DXGI shared-texture presenter for `SET_TAB_SURFACE`.
//!
//! Opens a cross-process DXGI shared texture (`D3D11_RESOURCE_MISC_SHARED` or
//! `D3D11_RESOURCE_MISC_SHARED_KEYEDMUTEX`) via `ID3D11Device::OpenSharedResource`,
//! validates its descriptor, optionally synchronizes via `IDXGIKeyedMutex`,
//! copies it into a local composition swap chain (`IDXGIFactory2::CreateSwapChainForComposition`),
//! sets the transform via `IDXGISwapChain2::SetMatrixTransform`, and presents it
//! for binding to WinUI 3 `ISwapChainPanelNative::SetSwapChain`.
const std = @import("std");

pub const BOOL = c_int;
pub const HRESULT = c_long;
pub const UINT = c_uint;
pub const DWORD = u32;
pub const HANDLE = *anyopaque;

pub const GUID = extern struct {
    Data1: u32,
    Data2: u16,
    Data3: u16,
    Data4: [8]u8,
};

pub const D3D11Error = error{
    D3D11Failed,
    InvalidTextureDesc,
    KeyedMutexTimeout,
};

pub const WAIT_TIMEOUT_HR: HRESULT = 0x00000102;
pub const WAIT_ABANDONED_HR: HRESULT = 0x00000080;

fn hrCheck(hr: HRESULT) D3D11Error!void {
    if (hr < 0) return error.D3D11Failed;
}

pub const D3D_DRIVER_TYPE = enum(c_int) {
    HARDWARE = 1,
};

pub const D3D_FEATURE_LEVEL = enum(c_int) {
    @"11_0" = 0xb000,
};

pub const D3D11_CREATE_DEVICE_BGRA_SUPPORT: UINT = 0x20;
pub const D3D11_SDK_VERSION: UINT = 7;
pub const DXGI_USAGE_RENDER_TARGET_OUTPUT: UINT = 0x20;
pub const D3D11_RESOURCE_MISC_SHARED_KEYEDMUTEX: UINT = 0x100;
pub const MAX_SURFACE_DIM: UINT = 8192;

pub const DXGI_FORMAT = enum(c_int) {
    B8G8R8A8_UNORM = 87,
};

pub const DXGI_SCALING = enum(c_int) {
    STRETCH = 0,
};

pub const DXGI_SWAP_EFFECT = enum(c_int) {
    FLIP_SEQUENTIAL = 3,
};

pub const DXGI_ALPHA_MODE = enum(c_int) {
    PREMULTIPLIED = 1,
    IGNORE = 2,
};

pub const DXGI_SAMPLE_DESC = extern struct {
    Count: UINT,
    Quality: UINT,
};

pub const DXGI_MATRIX_3X2_F = extern struct {
    _11: f32 = 1.0,
    _12: f32 = 0.0,
    _21: f32 = 0.0,
    _22: f32 = 1.0,
    _31: f32 = 0.0,
    _32: f32 = 0.0,
};

pub const DXGI_SWAP_CHAIN_DESC1 = extern struct {
    Width: UINT,
    Height: UINT,
    Format: DXGI_FORMAT,
    Stereo: BOOL,
    SampleDesc: DXGI_SAMPLE_DESC,
    BufferUsage: UINT,
    BufferCount: UINT,
    Scaling: DXGI_SCALING,
    SwapEffect: DXGI_SWAP_EFFECT,
    AlphaMode: DXGI_ALPHA_MODE,
    Flags: UINT,
};

pub const D3D11_TEXTURE2D_DESC = extern struct {
    Width: UINT,
    Height: UINT,
    MipLevels: UINT,
    ArraySize: UINT,
    Format: UINT,
    SampleDesc: DXGI_SAMPLE_DESC,
    Usage: UINT,
    BindFlags: UINT,
    CPUAccessFlags: UINT,
    MiscFlags: UINT,
};

/// Verify a shared texture is compatible with a single-sample, non-mipmapped
/// BGRA8 composition swap chain back buffer before `CopyResource`.
pub fn validateSharedTextureDesc(desc: D3D11_TEXTURE2D_DESC) D3D11Error!void {
    if (desc.Width == 0 or desc.Height == 0) return error.InvalidTextureDesc;
    if (desc.Width > MAX_SURFACE_DIM or desc.Height > MAX_SURFACE_DIM) return error.InvalidTextureDesc;
    if (desc.MipLevels != 1 or desc.ArraySize != 1) return error.InvalidTextureDesc;
    if (desc.Format != @as(UINT, @intCast(@intFromEnum(DXGI_FORMAT.B8G8R8A8_UNORM)))) return error.InvalidTextureDesc;
    if (desc.SampleDesc.Count != 1) return error.InvalidTextureDesc;
}

const VtblPlaceholder = *const anyopaque;

pub const IDXGIKeyedMutex = extern struct {
    pub const IID = GUID{
        .Data1 = 0x9d8e1289,
        .Data2 = 0xd7b3,
        .Data3 = 0x465f,
        .Data4 = .{ 0x81, 0x26, 0x25, 0x0e, 0x34, 0x9a, 0xf8, 0x5d },
    };
    lpVtbl: *const VTable,
    const VTable = extern struct {
        QueryInterface: VtblPlaceholder, // 0
        AddRef: VtblPlaceholder, // 1
        Release: *const fn (*anyopaque) callconv(.winapi) u32, // 2
        _pad: [5]VtblPlaceholder, // 3..7 (IDXGIObject + IDXGIDeviceSubObject)
        AcquireSync: *const fn (*anyopaque, u64, DWORD) callconv(.winapi) HRESULT, // 8
        ReleaseSync: *const fn (*anyopaque, u64) callconv(.winapi) HRESULT, // 9
    };
    pub fn release(self: *IDXGIKeyedMutex) void {
        _ = self.lpVtbl.Release(@ptrCast(self));
    }
    pub fn acquireSync(self: *IDXGIKeyedMutex, key: u64, timeout_ms: DWORD) D3D11Error!void {
        const hr = self.lpVtbl.AcquireSync(@ptrCast(self), key, timeout_ms);
        if (hr == WAIT_TIMEOUT_HR or hr == WAIT_ABANDONED_HR) return error.KeyedMutexTimeout;
        try hrCheck(hr);
    }
    pub fn releaseSync(self: *IDXGIKeyedMutex, key: u64) void {
        _ = self.lpVtbl.ReleaseSync(@ptrCast(self), key);
    }
};

test "keyed mutex timeout and abandoned producer guard a shared frame handoff" {
    const Stub = extern struct {
        mutex: IDXGIKeyedMutex,
        result: HRESULT,

        fn acquire(raw: *anyopaque, _: u64, _: DWORD) callconv(.winapi) HRESULT {
            const mutex: *IDXGIKeyedMutex = @ptrCast(@alignCast(raw));
            const self: *@This() = @fieldParentPtr("mutex", mutex);
            return self.result;
        }
    };
    const vtable: IDXGIKeyedMutex.VTable = .{
        .QueryInterface = undefined,
        .AddRef = undefined,
        .Release = undefined,
        ._pad = undefined,
        .AcquireSync = Stub.acquire,
        .ReleaseSync = undefined,
    };
    var stub: Stub = .{ .mutex = .{ .lpVtbl = &vtable }, .result = 0 };
    try stub.mutex.acquireSync(0, 50);
    stub.result = WAIT_TIMEOUT_HR;
    try std.testing.expectError(error.KeyedMutexTimeout, stub.mutex.acquireSync(0, 50));
    stub.result = WAIT_ABANDONED_HR;
    try std.testing.expectError(error.KeyedMutexTimeout, stub.mutex.acquireSync(0, 50));
}

pub const ID3D11Texture2D = extern struct {
    pub const IID = GUID{
        .Data1 = 0x6f15aaf2,
        .Data2 = 0xd208,
        .Data3 = 0x4e89,
        .Data4 = .{ 0x9a, 0xb4, 0x48, 0x95, 0x35, 0xd3, 0x4f, 0x9c },
    };
    lpVtbl: *const VTable,
    const VTable = extern struct {
        QueryInterface: *const fn (*anyopaque, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT, // 0
        AddRef: VtblPlaceholder, // 1
        Release: *const fn (*anyopaque) callconv(.winapi) u32, // 2
        GetDevice: VtblPlaceholder, // 3
        GetPrivateData: VtblPlaceholder, // 4
        SetPrivateData: VtblPlaceholder, // 5
        SetPrivateDataInterface: VtblPlaceholder, // 6
        GetType: VtblPlaceholder, // 7
        SetEvictionPriority: VtblPlaceholder, // 8
        GetEvictionPriority: VtblPlaceholder, // 9
        GetDesc: *const fn (*anyopaque, *D3D11_TEXTURE2D_DESC) callconv(.winapi) void, // 10
    };
    pub fn release(self: *ID3D11Texture2D) void {
        _ = self.lpVtbl.Release(@ptrCast(self));
    }
    pub fn getDesc(self: *ID3D11Texture2D) D3D11_TEXTURE2D_DESC {
        var desc: D3D11_TEXTURE2D_DESC = std.mem.zeroes(D3D11_TEXTURE2D_DESC);
        self.lpVtbl.GetDesc(@ptrCast(self), &desc);
        return desc;
    }
    pub fn queryKeyedMutex(self: *ID3D11Texture2D) ?*IDXGIKeyedMutex {
        var out: ?*anyopaque = null;
        const hr = self.lpVtbl.QueryInterface(@ptrCast(self), &IDXGIKeyedMutex.IID, &out);
        if (hr < 0 or out == null) return null;
        return @ptrCast(@alignCast(out.?));
    }
};

pub const ID3D11Device = extern struct {
    lpVtbl: *const VTable,
    const VTable = extern struct {
        QueryInterface: VtblPlaceholder, // 0
        AddRef: VtblPlaceholder, // 1
        Release: *const fn (*anyopaque) callconv(.winapi) u32, // 2
        _pad: [25]VtblPlaceholder, // 3..27
        OpenSharedResource: *const fn (*anyopaque, HANDLE, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT, // 28
    };
    pub fn release(self: *ID3D11Device) void {
        _ = self.lpVtbl.Release(@ptrCast(self));
    }
    pub fn openSharedTexture2D(self: *ID3D11Device, handle: HANDLE) D3D11Error!*ID3D11Texture2D {
        var out: ?*anyopaque = null;
        try hrCheck(self.lpVtbl.OpenSharedResource(@ptrCast(self), handle, &ID3D11Texture2D.IID, &out));
        return @ptrCast(@alignCast(out orelse return error.D3D11Failed));
    }
};

pub const ID3D11DeviceContext = extern struct {
    lpVtbl: *const VTable,
    const VTable = extern struct {
        QueryInterface: VtblPlaceholder, // 0
        AddRef: VtblPlaceholder, // 1
        Release: *const fn (*anyopaque) callconv(.winapi) u32, // 2
        _pad: [44]VtblPlaceholder, // 3..46
        CopyResource: *const fn (*anyopaque, *anyopaque, *anyopaque) callconv(.winapi) void, // 47
    };
    pub fn release(self: *ID3D11DeviceContext) void {
        _ = self.lpVtbl.Release(@ptrCast(self));
    }
    pub fn copyResource(self: *ID3D11DeviceContext, dst: *anyopaque, src: *anyopaque) void {
        self.lpVtbl.CopyResource(@ptrCast(self), dst, src);
    }
};

pub const IDXGISwapChain2 = extern struct {
    pub const IID = GUID{
        .Data1 = 0xa8be2ac4,
        .Data2 = 0x199f,
        .Data3 = 0x4946,
        .Data4 = .{ 0xb3, 0x31, 0x79, 0x59, 0x9f, 0xb9, 0x8d, 0xe7 },
    };
    lpVtbl: *const VTable,
    const VTable = extern struct {
        QueryInterface: VtblPlaceholder, // 0
        AddRef: VtblPlaceholder, // 1
        Release: *const fn (*anyopaque) callconv(.winapi) u32, // 2
        _pad: [31]VtblPlaceholder, // 3..33
        SetMatrixTransform: *const fn (*anyopaque, *const DXGI_MATRIX_3X2_F) callconv(.winapi) HRESULT, // 34
    };
    pub fn release(self: *IDXGISwapChain2) void {
        _ = self.lpVtbl.Release(@ptrCast(self));
    }
    pub fn setMatrixTransform(self: *IDXGISwapChain2, mat: *const DXGI_MATRIX_3X2_F) D3D11Error!void {
        try hrCheck(self.lpVtbl.SetMatrixTransform(@ptrCast(self), mat));
    }
};

pub const IDXGISwapChain1 = extern struct {
    lpVtbl: *const VTable,
    const VTable = extern struct {
        QueryInterface: *const fn (*anyopaque, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT, // 0
        AddRef: VtblPlaceholder, // 1
        Release: *const fn (*anyopaque) callconv(.winapi) u32, // 2
        _pad1: [5]VtblPlaceholder, // 3..7
        Present: *const fn (*anyopaque, UINT, UINT) callconv(.winapi) HRESULT, // 8
        GetBuffer: *const fn (*anyopaque, UINT, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT, // 9
        _pad2: [3]VtblPlaceholder, // 10..12
        ResizeBuffers: *const fn (*anyopaque, UINT, UINT, UINT, DXGI_FORMAT, UINT) callconv(.winapi) HRESULT, // 13
    };
    pub fn release(self: *IDXGISwapChain1) void {
        _ = self.lpVtbl.Release(@ptrCast(self));
    }
    pub fn present(self: *IDXGISwapChain1, sync_interval: UINT, flags: UINT) D3D11Error!void {
        try hrCheck(self.lpVtbl.Present(@ptrCast(self), sync_interval, flags));
    }
    pub fn getBuffer(self: *IDXGISwapChain1, buffer_index: UINT) D3D11Error!*ID3D11Texture2D {
        var out: ?*anyopaque = null;
        try hrCheck(self.lpVtbl.GetBuffer(@ptrCast(self), buffer_index, &ID3D11Texture2D.IID, &out));
        return @ptrCast(@alignCast(out orelse return error.D3D11Failed));
    }
    pub fn resizeBuffers(self: *IDXGISwapChain1, buffer_count: UINT, width: UINT, height: UINT, format: DXGI_FORMAT, flags: UINT) D3D11Error!void {
        try hrCheck(self.lpVtbl.ResizeBuffers(@ptrCast(self), buffer_count, width, height, format, flags));
    }
    pub fn querySwapChain2(self: *IDXGISwapChain1) D3D11Error!*IDXGISwapChain2 {
        var out: ?*anyopaque = null;
        try hrCheck(self.lpVtbl.QueryInterface(@ptrCast(self), &IDXGISwapChain2.IID, &out));
        return @ptrCast(@alignCast(out orelse return error.D3D11Failed));
    }
};

pub const IDXGIFactory2 = extern struct {
    pub const IID = GUID{
        .Data1 = 0x50c83a1c,
        .Data2 = 0xe072,
        .Data3 = 0x4c48,
        .Data4 = .{ 0x87, 0xb0, 0x36, 0x30, 0xfa, 0x36, 0xa6, 0xd0 },
    };
    lpVtbl: *const VTable,
    const VTable = extern struct {
        QueryInterface: VtblPlaceholder, // 0
        AddRef: VtblPlaceholder, // 1
        Release: *const fn (*anyopaque) callconv(.winapi) u32, // 2
        _pad: [21]VtblPlaceholder, // 3..23
        CreateSwapChainForComposition: *const fn (*anyopaque, *anyopaque, *const DXGI_SWAP_CHAIN_DESC1, ?*anyopaque, *?*IDXGISwapChain1) callconv(.winapi) HRESULT, // 24
    };
    pub fn release(self: *IDXGIFactory2) void {
        _ = self.lpVtbl.Release(@ptrCast(self));
    }
    pub fn createSwapChainForComposition(
        self: *IDXGIFactory2,
        device: *anyopaque,
        desc: *const DXGI_SWAP_CHAIN_DESC1,
    ) D3D11Error!*IDXGISwapChain1 {
        var sc: ?*IDXGISwapChain1 = null;
        try hrCheck(self.lpVtbl.CreateSwapChainForComposition(@ptrCast(self), device, desc, null, &sc));
        return sc orelse error.D3D11Failed;
    }
};

pub extern "d3d11" fn D3D11CreateDevice(
    pAdapter: ?*anyopaque,
    DriverType: D3D_DRIVER_TYPE,
    Software: ?*anyopaque,
    Flags: UINT,
    pFeatureLevels: ?[*]const D3D_FEATURE_LEVEL,
    FeatureLevels: UINT,
    SDKVersion: UINT,
    ppDevice: *?*ID3D11Device,
    pFeatureLevel: ?*D3D_FEATURE_LEVEL,
    ppImmediateContext: *?*ID3D11DeviceContext,
) callconv(.winapi) HRESULT;

pub extern "dxgi" fn CreateDXGIFactory1(
    riid: *const GUID,
    ppFactory: *?*anyopaque,
) callconv(.winapi) HRESULT;

test "validateSharedTextureDesc accepts BGRA8 single-sample 2D texture" {
    try validateSharedTextureDesc(.{
        .Width = 1200,
        .Height = 900,
        .MipLevels = 1,
        .ArraySize = 1,
        .Format = 87,
        .SampleDesc = .{ .Count = 1, .Quality = 0 },
        .Usage = 0,
        .BindFlags = 0,
        .CPUAccessFlags = 0,
        .MiscFlags = 0,
    });
}

test "validateSharedTextureDesc rejects wrong format or multisample" {
    try std.testing.expectError(error.InvalidTextureDesc, validateSharedTextureDesc(.{
        .Width = 1200,
        .Height = 900,
        .MipLevels = 1,
        .ArraySize = 1,
        .Format = 28, // R8G8B8A8_UNORM
        .SampleDesc = .{ .Count = 1, .Quality = 0 },
        .Usage = 0,
        .BindFlags = 0,
        .CPUAccessFlags = 0,
        .MiscFlags = 0,
    }));
    try std.testing.expectError(error.InvalidTextureDesc, validateSharedTextureDesc(.{
        .Width = 1200,
        .Height = 900,
        .MipLevels = 1,
        .ArraySize = 1,
        .Format = 87,
        .SampleDesc = .{ .Count = 4, .Quality = 0 },
        .Usage = 0,
        .BindFlags = 0,
        .CPUAccessFlags = 0,
        .MiscFlags = 0,
    }));
}
