//! Direct3D 11 设备，与截到的画面的读回。

use std::marker::PhantomData;

use windows::Graphics::DirectX::Direct3D11::{IDirect3DDevice, IDirect3DSurface};
use windows::Win32::Foundation::HMODULE;
use windows::Win32::Graphics::Direct3D::{D3D_DRIVER_TYPE, D3D_DRIVER_TYPE_HARDWARE, D3D_DRIVER_TYPE_WARP};
use windows::Win32::Graphics::Direct3D11::{
    D3D11_BOX, D3D11_CPU_ACCESS_READ, D3D11_CREATE_DEVICE_BGRA_SUPPORT, D3D11_MAP_READ, D3D11_MAPPED_SUBRESOURCE,
    D3D11_SDK_VERSION, D3D11_TEXTURE2D_DESC, D3D11_USAGE_STAGING, D3D11CreateDevice, ID3D11Device, ID3D11DeviceContext,
    ID3D11Texture2D,
};
use windows::Win32::Graphics::Dxgi::IDXGIDevice;
use windows::Win32::System::WinRT::Direct3D11::{CreateDirect3D11DeviceFromDXGIDevice, IDirect3DDxgiInterfaceAccess};
use windows::core::{Error, Interface, Result};

/// 截图用的图形设备。一个设备只在一条线程上使用。
pub(super) struct Gpu {
    device: ID3D11Device,
    context: ID3D11DeviceContext,
    winrt: IDirect3DDevice,
}

/// 纹理里的一块，左、上含，右、下不含。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct PixelArea {
    pub left: u32,
    pub top: u32,
    pub right: u32,
    pub bottom: u32,
}

impl PixelArea {
    pub fn width(&self) -> u32 {
        self.right - self.left
    }

    pub fn height(&self) -> u32 {
        self.bottom - self.top
    }
}

impl Gpu {
    /// 用**软件设备**（WARP）。截一次图只有一次拷贝、一次读回，用不上显卡；而在测试机上（2560×1440，NVIDIA），
    /// 硬件设备创建要 199 ms、占 69 MB 私有内存与 27 个线程，软件设备是 23 ms、17 MB（空闲几秒后降到 4 MB 以下）与 5 个，
    /// 代价是每次采集多约 5 ms CPU。软件设备也不受显卡驱动重置、双显卡切换的影响。
    pub fn new() -> Result<Self> {
        Self::with_driver(D3D_DRIVER_TYPE_WARP).or_else(|_| Self::with_driver(D3D_DRIVER_TYPE_HARDWARE))
    }

    fn with_driver(driver: D3D_DRIVER_TYPE) -> Result<Self> {
        let (mut device, mut context) = (None, None);
        // SAFETY: 输出指针在调用期间有效；软件模块句柄按文档为空。
        unsafe {
            D3D11CreateDevice(
                None,
                driver,
                HMODULE::default(),
                D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                None,
                D3D11_SDK_VERSION,
                Some(&mut device),
                None,
                Some(&mut context),
            )?;
        }
        let (Some(device), Some(context)) = (device, context) else { return Err(Error::empty()) };
        // SAFETY: `device` 是刚创建的有效设备。
        let winrt = unsafe { CreateDirect3D11DeviceFromDXGIDevice(&device.cast::<IDXGIDevice>()?) }?.cast()?;
        Ok(Self { device, context, winrt })
    }

    pub fn winrt(&self) -> &IDirect3DDevice {
        &self.winrt
    }

    /// 设备已经失效，之后的一切调用都会失败，只能重新创建。
    pub fn is_lost(&self) -> bool {
        // SAFETY: 没有前提。
        unsafe { self.device.GetDeviceRemovedReason() }.is_err()
    }

    /// 把画面里 `area` 这一块搬到内存，交给 `visit` 读。`area` 超出纹理的部分裁掉，裁完为空时报错。
    pub fn read<R>(
        &self,
        surface: &IDirect3DSurface,
        area: PixelArea,
        visit: impl FnOnce(&Pixels<'_>) -> R,
    ) -> Result<R> {
        let access: IDirect3DDxgiInterfaceAccess = surface.cast()?;
        // SAFETY: 截图的画面背后就是一张二维纹理；类型不符时返回错误。
        let source: ID3D11Texture2D = unsafe { access.GetInterface() }?;
        let mut desc = D3D11_TEXTURE2D_DESC::default();
        // SAFETY: 输出指针有效。
        unsafe { source.GetDesc(&mut desc) };
        let area = PixelArea { right: area.right.min(desc.Width), bottom: area.bottom.min(desc.Height), ..area };
        if area.left >= area.right || area.top >= area.bottom {
            return Err(Error::empty());
        }
        let staging = self.staging(&desc, area.width(), area.height())?;
        let region =
            D3D11_BOX { left: area.left, top: area.top, front: 0, right: area.right, bottom: area.bottom, back: 1 };
        // SAFETY: 两张纹理格式相同，`region` 在源纹理之内，大小等于目标纹理。
        unsafe { self.context.CopySubresourceRegion(&staging, 0, 0, 0, 0, &source, 0, Some(&region)) };
        let mapping = Mapping::new(&self.context, &staging)?;
        Ok(visit(&mapping.pixels(area.width(), area.height())))
    }

    fn staging(&self, source: &D3D11_TEXTURE2D_DESC, width: u32, height: u32) -> Result<ID3D11Texture2D> {
        let desc = D3D11_TEXTURE2D_DESC {
            Width: width,
            Height: height,
            Usage: D3D11_USAGE_STAGING,
            BindFlags: 0,
            CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
            MiscFlags: 0,
            ..*source
        };
        let mut texture = None;
        // SAFETY: 描述与输出指针有效。
        unsafe { self.device.CreateTexture2D(&desc, None, Some(&mut texture)) }?;
        texture.ok_or_else(Error::empty)
    }
}

/// 映射到内存的纹理，释放时解除映射。
struct Mapping<'a> {
    context: &'a ID3D11DeviceContext,
    texture: &'a ID3D11Texture2D,
    mapped: D3D11_MAPPED_SUBRESOURCE,
}

impl<'a> Mapping<'a> {
    fn new(context: &'a ID3D11DeviceContext, texture: &'a ID3D11Texture2D) -> Result<Self> {
        let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
        // SAFETY: `texture` 是允许 CPU 读取的暂存纹理，没有别的映射。
        unsafe { context.Map(texture, 0, D3D11_MAP_READ, 0, Some(&mut mapped)) }?;
        Ok(Self { context, texture, mapped })
    }

    /// `width` × `height` 必须是这张纹理的尺寸。
    fn pixels(&self, width: u32, height: u32) -> Pixels<'_> {
        Pixels {
            start: self.mapped.pData.cast(),
            stride: self.mapped.RowPitch as usize,
            width: width as usize,
            height: height as usize,
            mapping: PhantomData,
        }
    }
}

impl Drop for Mapping<'_> {
    fn drop(&mut self) {
        // SAFETY: 由 `new` 映射，只在这里解除一次。
        unsafe { self.context.Unmap(self.texture, 0) };
    }
}

/// 映射期间的像素。
pub(super) struct Pixels<'a> {
    start: *const u8,
    stride: usize,
    pub width: usize,
    pub height: usize,
    mapping: PhantomData<&'a [u8]>,
}

impl Pixels<'_> {
    /// 第 `y` 行，每个像素 `bytes_per_pixel` 字节（由创建帧池时要的格式决定，不超过 `stride / width`）。
    pub fn row(&self, y: usize, bytes_per_pixel: usize) -> &[u8] {
        let length = self.width * bytes_per_pixel;
        assert!(y < self.height && length <= self.stride);
        // SAFETY: 映射的内存有 `stride × height` 字节，上面保证了这一行在里面；映射在 `self` 存活期间有效且只读。
        unsafe { std::slice::from_raw_parts(self.start.add(y * self.stride), length) }
    }
}
