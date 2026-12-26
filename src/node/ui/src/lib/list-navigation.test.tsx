import { fireEvent, render, screen } from '@testing-library/react'
import { describe, expect, test, vi } from 'vitest'
import { moveSelection, useArrowKeys, useCommandKey, type ListMove } from './list-navigation'
import { setPlatform } from './platform'

describe('moving the selection', () => {
  const order = ['a', 'b', 'c', 'd', 'e', 'f', 'g']

  test('starts at the first item and stops at both ends', () => {
    expect(moveSelection(order, undefined, 1)).toBe('a')
    expect(moveSelection(order, undefined, -1)).toBeUndefined()
    expect(moveSelection(order, 'a', 1)).toBe('b')
    expect(moveSelection(order, 'a', -1)).toBeUndefined()
    expect(moveSelection(order, 'g', 1)).toBeUndefined()
    expect(moveSelection([], 'a', 1)).toBeUndefined()
  })

  test('moves by rows in a grid and lands on the last item of a short row', () => {
    expect(moveSelection(order, 'b', 3)).toBe('e')
    expect(moveSelection(order, 'f', 3)).toBe('g')
    expect(moveSelection(order, 'b', -3)).toBe('a')
  })

  test('starts over when the selected item is gone', () => {
    expect(moveSelection(order, 'deleted', 1)).toBe('a')
  })
})

describe('keys', () => {
  function Page({ move, find }: { move: (direction: ListMove) => boolean; find?: () => void }) {
    useArrowKeys(move)
    useCommandKey('f', find ?? (() => undefined))
    return <input aria-label="search" />
  }

  test('arrow keys move, except in text fields, with modifiers and under an open layer', () => {
    const move = vi.fn(() => true)
    const { rerender } = render(<Page move={move} />)
    expect(fireEvent.keyDown(document.body, { key: 'ArrowDown' })).toBe(false)
    expect(move).toHaveBeenCalledWith('down')
    move.mockClear()

    fireEvent.keyDown(screen.getByRole('textbox'), { key: 'ArrowLeft' })
    fireEvent.keyDown(document.body, { key: 'ArrowLeft', metaKey: true })
    rerender(
      <>
        <Page move={move} />
        <div role="dialog" />
      </>,
    )
    fireEvent.keyDown(document.body, { key: 'ArrowLeft' })
    expect(move).not.toHaveBeenCalled()
  })

  test('let the page scroll when there is nowhere to go', () => {
    render(<Page move={() => false} />)
    expect(fireEvent.keyDown(document.body, { key: 'ArrowDown' })).toBe(true)
  })

  test('shortcuts use the command key of each system', () => {
    const find = vi.fn()
    render(<Page move={() => false} find={find} />)
    fireEvent.keyDown(document.body, { key: 'f', ctrlKey: true })
    expect(find).not.toHaveBeenCalled()
    fireEvent.keyDown(document.body, { key: 'f', metaKey: true })
    expect(find).toHaveBeenCalledTimes(1)

    setPlatform('windows')
    fireEvent.keyDown(document.body, { key: 'f', metaKey: true })
    expect(find).toHaveBeenCalledTimes(1)
    fireEvent.keyDown(document.body, { key: 'F', ctrlKey: true })
    expect(find).toHaveBeenCalledTimes(2)
    fireEvent.keyDown(document.body, { key: 'f', ctrlKey: true, altKey: true })
    fireEvent.keyDown(document.body, { key: 'f', ctrlKey: true, shiftKey: true })
    expect(find).toHaveBeenCalledTimes(2)
  })

  test('shortcuts with an arrow key leave the caret of a text field alone', () => {
    const back = vi.fn()
    function Days() {
      useCommandKey('ArrowLeft', back)
      return <input aria-label="search" />
    }
    render(<Days />)
    expect(fireEvent.keyDown(screen.getByRole('textbox'), { key: 'ArrowLeft', metaKey: true })).toBe(true)
    expect(back).not.toHaveBeenCalled()
    fireEvent.keyDown(document.body, { key: 'ArrowLeft', metaKey: true })
    expect(back).toHaveBeenCalledTimes(1)
  })
})
