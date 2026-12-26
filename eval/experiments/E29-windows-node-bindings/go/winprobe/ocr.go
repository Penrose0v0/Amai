//go:build windows

package main

import (
	"errors"
	"strings"
	"time"
	"unsafe"

	"github.com/go-ole/go-ole"
	"github.com/saltosystems/winrt-go/windows/foundation"
	"github.com/saltosystems/winrt-go/windows/foundation/collections"
	"github.com/saltosystems/winrt-go/windows/globalization"
	"github.com/saltosystems/winrt-go/windows/graphics/imaging"
	"github.com/saltosystems/winrt-go/windows/media/ocr"
	"github.com/saltosystems/winrt-go/windows/storage/streams"
)

type recognized struct {
	text         string
	lines, words int
}

// each 遍历 IVectorView<T>：生成的绑定没有泛型，元素类型由调用方断言。
func each[T any](list *collections.IVectorView, visit func(*T) error) error {
	n, err := list.GetSize()
	for i := uint32(0); err == nil && i < n; i++ {
		var item unsafe.Pointer
		if item, err = list.GetAt(i); err == nil {
			err = visit((*T)(item))
			(*ole.IUnknown)(item).Release()
		}
	}
	return err
}

func ocrLanguages() (tags []string, err error) {
	list, err := ocr.OcrEngineGetAvailableRecognizerLanguages()
	if err != nil {
		return nil, err
	}
	defer list.Release()
	return tags, each(list, func(l *globalization.Language) error {
		tag, err := l.GetLanguageTag()
		tags = append(tags, tag)
		return err
	})
}

func recognize(f frame, tag string) (r recognized, err error) {
	language, err := globalization.LanguageCreateLanguage(tag)
	if err != nil {
		return r, err
	}
	defer language.Release()
	if ok, err := ocr.OcrEngineIsLanguageSupported(language); err != nil || !ok {
		return r, errors.New("language pack not installed")
	}
	engine, err := ocr.OcrEngineTryCreateFromLanguage(language)
	if err != nil {
		return r, err
	}
	defer engine.Release()
	writer, err := streams.NewDataWriter()
	if err != nil {
		return r, err
	}
	defer writer.Release()
	if err = writer.WriteBytes(uint32(len(f.pixels)), f.pixels); err != nil {
		return r, err
	}
	buffer, err := writer.DetachBuffer()
	if err != nil {
		return r, err
	}
	defer buffer.Release()
	bitmap, err := imaging.SoftwareBitmapCreateCopyFromBuffer(buffer, imaging.BitmapPixelFormatBgra8, int32(f.width), int32(f.height))
	if err != nil {
		return r, err
	}
	defer bitmap.Release()
	defer bitmap.Close()
	operation, err := engine.RecognizeAsync(bitmap)
	if err != nil {
		return r, err
	}
	defer operation.Release()
	if err = await(operation); err != nil {
		return r, err
	}
	p, err := operation.GetResults()
	if err != nil {
		return r, err
	}
	result := (*ocr.OcrResult)(p)
	defer result.Release()
	lines, err := result.GetLines()
	if err != nil {
		return r, err
	}
	defer lines.Release()
	var text strings.Builder
	err = each(lines, func(line *ocr.OcrLine) error {
		r.lines++
		words, err := line.GetWords()
		if err != nil {
			return err
		}
		defer words.Release()
		if err = each(words, func(word *ocr.OcrWord) error { r.words++; _, err := word.GetBoundingRect(); return err }); err != nil {
			return err
		}
		s, err := line.GetText()
		text.WriteString(s + "\n")
		return err
	})
	r.text = text.String()
	return r, err
}

// await 轮询状态。完成回调要用 Go 实现一个 COM 委托；轮询 1 ms 足够，也避开回调的生命周期问题。
func await(operation *foundation.IAsyncOperation) error {
	itf, err := operation.QueryInterface(ole.NewGUID(foundation.GUIDIAsyncInfo))
	if err != nil {
		return err
	}
	defer itf.Release()
	info := (*foundation.IAsyncInfo)(unsafe.Pointer(itf))
	for {
		status, err := info.GetStatus()
		if err != nil {
			return err
		}
		switch status {
		case foundation.AsyncStatusCompleted:
			return nil
		case foundation.AsyncStatusStarted:
			time.Sleep(time.Millisecond)
		default:
			return errors.New("async operation failed")
		}
	}
}
