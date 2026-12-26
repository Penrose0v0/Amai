//go:build windows

package main

import (
	"strings"
	"unsafe"

	"github.com/go-ole/go-ole"
)

// UI Automation 的虚表序号（UIAutomationClient.idl，与 windows crate 的 Vtbl 定义核对过）。
const (
	automationElementFromHandleBuildCache = 10
	automationCreateCacheRequest          = 20
	automation2SetConnectionTimeout       = 61
	automation2SetTransactionTimeout      = 63
	requestAddProperty                    = 3
	requestSetTreeScope                   = 7
	elementGetCachedPropertyValue         = 12
	elementGetCachedChildren              = 19
	elementCachedControlType              = 53
	elementCachedName                     = 55
	elementCachedIsPassword               = 67
	elementCachedBoundingRectangle        = 75
	arrayLength                           = 3
	arrayGetElement                       = 4

	propertyBoundingRectangle, propertyControlType, propertyName = 30001, 30003, 30005
	propertyIsPassword, propertyValueValue                       = 30019, 30045
	treeScopeSubtree                                             = 7
)

type tree struct {
	nodes int
	text  string
}

type uiaReader struct{ automation *com }

func newUIAReader(timeoutMS uintptr) (*uiaReader, error) {
	unknown, err := ole.CreateInstance(ole.NewGUID("E22AD333-B25F-460C-83D0-0581107395C9"), ole.NewGUID("34723AFF-0C9D-49D0-9896-7AB52DF8CD8A"))
	if err != nil {
		return nil, err
	}
	r := &uiaReader{asCOM(unknown)}
	if err = r.automation.call(automation2SetConnectionTimeout, timeoutMS); err == nil {
		err = r.automation.call(automation2SetTransactionTimeout, timeoutMS)
	}
	return r, err
}

func takeBSTR(s *uint16) string {
	if s == nil {
		return ""
	}
	defer call(oleaut32, "SysFreeString", uintptr(unsafe.Pointer(s)))
	return ole.BstrToString(s)
}

func (r *uiaReader) read(hwnd uintptr, budget int) (t tree, err error) {
	var request, root *com
	if err = r.automation.call(automationCreateCacheRequest, uintptr(unsafe.Pointer(&request))); err != nil {
		return t, err
	}
	defer request.release()
	for _, property := range []uintptr{propertyName, propertyControlType, propertyBoundingRectangle, propertyIsPassword, propertyValueValue} {
		if err = request.call(requestAddProperty, property); err != nil {
			return t, err
		}
	}
	if err = request.call(requestSetTreeScope, treeScopeSubtree); err != nil {
		return t, err
	}
	if err = r.automation.call(automationElementFromHandleBuildCache, hwnd, uintptr(unsafe.Pointer(request)), uintptr(unsafe.Pointer(&root))); err != nil {
		return t, err
	}
	var text strings.Builder
	stack := []*com{root}
	defer func() {
		for _, element := range stack {
			element.release()
		}
		t.text = text.String()
	}()
	for len(stack) > 0 && t.nodes < budget {
		element := stack[len(stack)-1]
		stack = stack[:len(stack)-1]
		t.nodes++
		if err = r.visit(element, &text, &stack); err != nil {
			return t, err
		}
	}
	return t, nil
}

func (r *uiaReader) visit(element *com, text *strings.Builder, stack *[]*com) error {
	defer element.release()
	var password, controlType int32
	var bounds rect
	if err := element.call(elementCachedIsPassword, uintptr(unsafe.Pointer(&password))); err != nil {
		return err
	}
	if password == 0 {
		var name *uint16
		if err := element.call(elementCachedName, uintptr(unsafe.Pointer(&name))); err != nil {
			return err
		}
		var value ole.VARIANT
		element.call(elementGetCachedPropertyValue, propertyValueValue, uintptr(unsafe.Pointer(&value)))
		valueText, _ := value.Value().(string)
		value.Clear()
		for _, s := range []string{takeBSTR(name), valueText} {
			if s != "" {
				text.WriteString(s + "\n")
			}
		}
	}
	element.call(elementCachedControlType, uintptr(unsafe.Pointer(&controlType)))
	element.call(elementCachedBoundingRectangle, uintptr(unsafe.Pointer(&bounds)))
	var children *com
	if element.call(elementGetCachedChildren, uintptr(unsafe.Pointer(&children))) != nil || children == nil {
		return nil
	}
	defer children.release()
	var n int32
	children.call(arrayLength, uintptr(unsafe.Pointer(&n)))
	for i := n - 1; i >= 0; i-- {
		var child *com
		if err := children.call(arrayGetElement, uintptr(i), uintptr(unsafe.Pointer(&child))); err != nil {
			return err
		}
		*stack = append(*stack, child)
	}
	return nil
}
