//! Windows.Graphics.Capture：每次为一块显示器建一个会话、取一帧、关掉（与 macOS 的单帧截图同样的用法）。
use crate::imaging::Frame;
use crate::windows_list::Monitor;
use std::time::{Duration, Instant};
use windows::Graphics::Capture::*;
use windows::Graphics::DirectX::Direct3D11::IDirect3DDevice;
use windows::Graphics::DirectX::DirectXPixelFormat;
use windows::Win32::Foundation::{E_FAIL, HMODULE, HWND};
use windows::Win32::Graphics::Direct3D::*;
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Dxgi::IDXGIDevice;
use windows::Win32::System::WinRT::Direct3D11::*;
use windows::Win32::System::WinRT::Graphics::Capture::IGraphicsCaptureItemInterop;
use windows::core::*;

pub struct Grabber {
    device: ID3D11Device,
    context: ID3D11DeviceContext,
    pool: Direct3D11CaptureFramePool,
    session: GraphicsCaptureSession,
    pub border_disabled: bool,
}

impl Grabber {
    pub fn new(monitor: &Monitor) -> Result<Self> {
        Self::start(|interop| unsafe { interop.CreateForMonitor(monitor.handle) })
    }

    /// 只截一个窗口：别的窗口（包括盖在它上面的）的像素不会进入本进程。
    pub fn for_window(hwnd: HWND) -> Result<Self> {
        Self::start(|interop| unsafe { interop.CreateForWindow(hwnd) })
    }

    fn start(item: impl FnOnce(&IGraphicsCaptureItemInterop) -> Result<GraphicsCaptureItem>) -> Result<Self> {
        unsafe {
            let (mut device, mut context) = (None, None);
            for driver in [D3D_DRIVER_TYPE_HARDWARE, D3D_DRIVER_TYPE_WARP] {
                if D3D11CreateDevice(None, driver, HMODULE::default(), D3D11_CREATE_DEVICE_BGRA_SUPPORT, None, D3D11_SDK_VERSION, Some(&mut device), None, Some(&mut context)).is_ok() {
                    break;
                }
            }
            let (Some(device), Some(context)) = (device, context) else { return Err(E_FAIL.into()) };
            let direct3d: IDirect3DDevice = CreateDirect3D11DeviceFromDXGIDevice(&device.cast::<IDXGIDevice>()?)?.cast()?;
            let interop = factory::<GraphicsCaptureItem, IGraphicsCaptureItemInterop>()?;
            let item = item(&interop)?;
            let pool = Direct3D11CaptureFramePool::CreateFreeThreaded(&direct3d, DirectXPixelFormat::B8G8R8A8UIntNormalized, 1, item.Size()?)?;
            let session = pool.CreateCaptureSession(&item)?;
            let _ = session.SetIsCursorCaptureEnabled(false);
            // Windows 11 才有；失败时屏幕上会出现黄色边框。
            let border_disabled = session.SetIsBorderRequired(false).is_ok();
            session.StartCapture()?;
            Ok(Self { device, context, pool, session, border_disabled })
        }
    }

    pub fn grab(&mut self) -> Result<Frame> {
        let deadline = Instant::now() + Duration::from_secs(2);
        let captured = loop {
            match self.pool.TryGetNextFrame() {
                Ok(frame) => break frame,
                Err(e) if Instant::now() > deadline => return Err(e),
                Err(_) => std::thread::sleep(Duration::from_millis(2)),
            }
        };
        unsafe {
            let texture: ID3D11Texture2D = captured.Surface()?.cast::<IDirect3DDxgiInterfaceAccess>()?.GetInterface()?;
            let mut desc = D3D11_TEXTURE2D_DESC::default();
            texture.GetDesc(&mut desc);
            desc.Usage = D3D11_USAGE_STAGING;
            desc.BindFlags = 0;
            desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ.0 as u32;
            desc.MiscFlags = 0;
            let mut staging = None;
            self.device.CreateTexture2D(&desc, None, Some(&mut staging))?;
            let staging = staging.unwrap();
            self.context.CopyResource(&staging, &texture);
            let mut map = D3D11_MAPPED_SUBRESOURCE::default();
            self.context.Map(&staging, 0, D3D11_MAP_READ, 0, Some(&mut map))?;
            let (w, h) = (desc.Width as usize, desc.Height as usize);
            let mut pixels = Vec::with_capacity(w * h * 4);
            for y in 0..h {
                pixels.extend_from_slice(std::slice::from_raw_parts(map.pData.cast::<u8>().add(y * map.RowPitch as usize), w * 4));
            }
            self.context.Unmap(&staging, 0);
            let _ = captured.Close();
            Ok(Frame { width: w, height: h, pixels })
        }
    }
}

impl Drop for Grabber {
    fn drop(&mut self) {
        let _ = self.session.Close();
        let _ = self.pool.Close();
    }
}
