//go:build windows

package main

import (
	"errors"
	"time"
	"unsafe"

	"github.com/go-ole/go-ole"
	"github.com/saltosystems/winrt-go/windows/graphics/capture"
	"github.com/saltosystems/winrt-go/windows/graphics/directx"
	"github.com/saltosystems/winrt-go/windows/graphics/directx/direct3d11"
)

type grabber struct {
	device, context, direct3d *com
	pool                      *capture.Direct3D11CaptureFramePool
	session                   *capture.GraphicsCaptureSession
	borderDisabled            bool
}

// IGraphicsCaptureItemInterop 的虚表序号。
const interopCreateForWindow, interopCreateForMonitor = 3, 4

func newGrabber(m monitor) (*grabber, error) { return startGrabber(interopCreateForMonitor, m.handle) }

// newWindowGrabber 只截一个窗口：别的窗口（包括盖在它上面的）的像素不会进入本进程。
func newWindowGrabber(hwnd uintptr) (*grabber, error) {
	return startGrabber(interopCreateForWindow, hwnd)
}

func startGrabber(create int, target uintptr) (g *grabber, err error) {
	g = &grabber{}
	defer func() {
		if err != nil {
			g.close()
		}
	}()
	const bgraSupport, sdkVersion, hardware, warp = 0x20, 7, 1, 5
	for _, driver := range []uintptr{hardware, warp} {
		err = check(call(d3d11, "D3D11CreateDevice", 0, driver, 0, bgraSupport, 0, 0, sdkVersion, uintptr(unsafe.Pointer(&g.device)), 0, uintptr(unsafe.Pointer(&g.context))))
		if err == nil {
			break
		}
	}
	if err != nil {
		return g, err
	}
	dxgi, err := g.device.query("54EC77FA-1377-44E6-8C32-88FD5F44C84C") // IDXGIDevice
	if err != nil {
		return g, err
	}
	defer dxgi.release()
	var inspectable *com
	if err = check(call(d3d11, "CreateDirect3D11DeviceFromDXGIDevice", uintptr(unsafe.Pointer(dxgi)), uintptr(unsafe.Pointer(&inspectable)))); err != nil {
		return g, err
	}
	defer inspectable.release()
	if g.direct3d, err = inspectable.query(direct3d11.GUIDIDirect3DDevice); err != nil {
		return g, err
	}
	factory, err := ole.RoGetActivationFactory("Windows.Graphics.Capture.GraphicsCaptureItem", ole.NewGUID("3628E81B-3CAC-4C60-B7F4-23CE0E0C3356"))
	if err != nil {
		return g, err
	}
	defer factory.Release()
	var item *capture.GraphicsCaptureItem
	// IID 是 IGraphicsCaptureItem。
	if err = (*com)(unsafe.Pointer(factory)).call(create, target, uintptr(unsafe.Pointer(ole.NewGUID("79C3F95B-31F7-4EC2-A464-632EF5D30760"))), uintptr(unsafe.Pointer(&item))); err != nil {
		return g, err
	}
	defer item.Release()
	size, err := item.GetSize()
	if err != nil {
		return g, err
	}
	if g.pool, err = capture.Direct3D11CaptureFramePoolCreateFreeThreaded((*direct3d11.IDirect3DDevice)(unsafe.Pointer(g.direct3d)), directx.DirectXPixelFormatB8G8R8A8UIntNormalized, 1, size); err != nil {
		return g, err
	}
	if g.session, err = g.pool.CreateCaptureSession(item); err != nil {
		return g, err
	}
	// 生成的方法内部用 MustQueryInterface：旧系统没有这个接口时会 panic，而不是返回错误。
	try := func(f func() error) (ok bool) {
		defer func() { recover() }()
		return f() == nil
	}
	try(func() error { return g.session.SetIsCursorCaptureEnabled(false) })
	g.borderDisabled = try(func() error { return g.session.SetIsBorderRequired(false) })
	return g, g.session.StartCapture()
}

func (g *grabber) grab() (f frame, err error) {
	deadline := time.Now().Add(2 * time.Second)
	var captured *capture.Direct3D11CaptureFrame
	for {
		if captured, err = g.pool.TryGetNextFrame(); err != nil {
			return f, err
		} else if captured != nil {
			break
		} else if time.Now().After(deadline) {
			return f, errors.New("no frame")
		}
		time.Sleep(2 * time.Millisecond)
	}
	defer captured.Release()
	defer captured.Close()
	surface, err := captured.GetSurface()
	if err != nil {
		return f, err
	}
	defer surface.Release()
	access, err := (*com)(unsafe.Pointer(surface)).query("A9B3D012-3DF2-4EE3-B8D1-8695F457D3C1") // IDirect3DDxgiInterfaceAccess
	if err != nil {
		return f, err
	}
	defer access.release()
	var texture, staging *com
	if err = access.call(3, uintptr(unsafe.Pointer(ole.NewGUID("6F15AAF2-D208-4E89-9AB4-489535D34F9C"))), uintptr(unsafe.Pointer(&texture))); err != nil {
		return f, err
	}
	defer texture.release()
	var desc struct{ width, height, mips, array, format, samples, quality, usage, bind, cpu, misc uint32 }
	texture.call(10, uintptr(unsafe.Pointer(&desc))) // GetDesc
	desc.usage, desc.bind, desc.cpu, desc.misc = 3, 0, 0x20000, 0
	if err = g.device.call(5, uintptr(unsafe.Pointer(&desc)), 0, uintptr(unsafe.Pointer(&staging))); err != nil { // CreateTexture2D
		return f, err
	}
	defer staging.release()
	g.context.call(47, uintptr(unsafe.Pointer(staging)), uintptr(unsafe.Pointer(texture))) // CopyResource
	var mapped struct {
		data                 unsafe.Pointer
		rowPitch, depthPitch uint32
	}
	if err = g.context.call(14, uintptr(unsafe.Pointer(staging)), 0, 1, 0, uintptr(unsafe.Pointer(&mapped))); err != nil { // Map
		return f, err
	}
	f = frame{int(desc.width), int(desc.height), make([]byte, int(desc.width*desc.height*4))}
	for y := range f.height {
		copy(f.pixels[y*f.width*4:(y+1)*f.width*4], unsafe.Slice((*byte)(unsafe.Add(mapped.data, y*int(mapped.rowPitch))), f.width*4))
	}
	g.context.call(15, uintptr(unsafe.Pointer(staging)), 0) // Unmap
	return f, nil
}

// 没有析构：每个引用都要手工释放，漏一个就是显存泄漏。
func (g *grabber) close() {
	if g.session != nil {
		g.session.Close()
		g.session.Release()
	}
	if g.pool != nil {
		g.pool.Close()
		g.pool.Release()
	}
	g.direct3d.release()
	g.context.release()
	g.device.release()
}

func grabOnce(g *grabber, err error) (frame, error) {
	if err != nil {
		return frame{}, err
	}
	defer g.close()
	return g.grab()
}
