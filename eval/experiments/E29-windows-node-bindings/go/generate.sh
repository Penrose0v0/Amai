#!/bin/zsh
# 用 winrt-go 的生成器生成截屏与 OCR 的 WinRT 绑定，放进 winrt/（不入库）。
set -euo pipefail
cd "${0:h}"
commit=b298124d747210d4fbbe9afdab2ceefe2fcde8dd
rm -rf winrt && git clone -q https://github.com/saltosystems/winrt-go winrt && git -C winrt checkout -q $commit
cd winrt && export GOFLAGS=-mod=mod
go build -o gen ./cmd/winrt-go-gen
g() { local class=$1; shift; local a=(); for m in "$@"; do a+=(-method-filter $m); done; ./gen -class $class $a 2>&1 | grep -v level=info || true; }
g Windows.Media.Ocr.OcrEngine; g Windows.Media.Ocr.OcrResult; g Windows.Media.Ocr.OcrLine; g Windows.Media.Ocr.OcrWord
g Windows.Globalization.Language CreateLanguage get_LanguageTag '!*'
g Windows.Graphics.SizeInt32; g Windows.Foundation.Rect
for c in DirectXPixelFormat Direct3D11.IDirect3DDevice Direct3D11.IDirect3DSurface Direct3D11.Direct3DSurfaceDescription Direct3D11.Direct3DMultisampleDescription; do g Windows.Graphics.DirectX.$c; done
g Windows.Graphics.Capture.GraphicsCaptureItem get_Size get_DisplayName '!*'
g Windows.Graphics.Capture.Direct3D11CaptureFramePool '!get_DispatcherQueue' '*'
g Windows.Graphics.Capture.Direct3D11CaptureFrame get_Surface get_ContentSize get_SystemRelativeTime Close '!*'
g Windows.Graphics.Capture.GraphicsCaptureSession
g Windows.Graphics.Imaging.SoftwareBitmap CreateCopyFromBuffer CreateCopyWithAlphaFromBuffer Close get_PixelWidth '!*'
g Windows.Graphics.Imaging.BitmapPixelFormat; g Windows.Graphics.Imaging.BitmapAlphaMode
# 生成器缺陷 1：结构体引用了别的包却没有 import。
sed -i '' 's#^package direct3d11$#package direct3d11\n\nimport "github.com/saltosystems/winrt-go/windows/graphics/directx"#' windows/graphics/directx/direct3d11/direct3dsurfacedescription.go
# 生成器缺陷 2：把 8 字节的 SizeInt32 按指针传。x64 与 arm64 的调用约定都要求不超过 8 字节的结构体按值放进寄存器。
# AMAI_KEEP_SIZE_BUG=1 时保留缺陷，用来观察它的后果。
if [[ -z ${AMAI_KEEP_SIZE_BUG:-} ]]; then
  sed -i '' 's#uintptr(unsafe.Pointer(&size)), #*(*uintptr)(unsafe.Pointer(\&size)), #' windows/graphics/capture/direct3d11captureframepool.go
  grep -c '\*(\*uintptr)(unsafe.Pointer(&size))' windows/graphics/capture/direct3d11captureframepool.go
fi
