import { fireEvent, screen, waitFor, within } from '@testing-library/react'
import { describe, expect, test } from 'vitest'
import { PrivacyLevel } from '@/gen/amai/v1/common_pb'
import { PeopleService } from '@/gen/amai/v1/people_pb'
import { call } from '@/lib/rpc'
import { expectNoDialog, openSocial, personNamed, personPage, type SocialPage } from './test-people'

const dialog = async (name: string) => within(await screen.findByRole('dialog', { name }))

async function create({ page, user }: SocialPage) {
  await page.findByText('7 位')
  await user.click(screen.getByRole('button', { name: '新建' }))
  await user.click(await screen.findByRole('menuitem', { name: '新建人物' }))
  return dialog('新建人物')
}

async function edit(view: SocialPage, card: RegExp, name: string) {
  const person = await view.openPerson(card, name)
  await view.user.click(person.getByRole('button', { name: '编辑' }))
  return { person, form: await dialog('编辑人物') }
}

describe('a new profile', () => {
  test('is checked before it is sent, and opens once it is there', async () => {
    const view = await openSocial()
    const { user, world } = view
    const form = await create(view)
    const name = form.getByRole('textbox', { name: '名称' })
    await waitFor(() => expect(name).toHaveFocus())
    const save = () => user.click(form.getByRole('button', { name: '保存' }))
    await save()
    expect(form.getByRole('alert')).toHaveTextContent('名称不能为空。')
    expect(name).toBeInvalid()

    // 同名只是提醒，不拦着：可以是另一个人。
    await user.type(name, ' 小林 ')
    expect(form.queryByRole('alert')).toBeNull()
    expect(form.getByRole('status')).toHaveTextContent('同名不代表是同一个人')
    await user.clear(name)
    await user.type(name, '周  然')
    expect(form.queryByRole('status')).toBeNull()

    await user.click(form.getByRole('button', { name: '添加别名' }))
    expect(form.getByRole('textbox', { name: '别名' })).toHaveFocus()
    await user.keyboard('小周')
    await user.type(form.getByRole('textbox', { name: '关系' }), '室友')
    await user.click(form.getByRole('button', { name: '添加一项' }))
    const custom = within(form.getByRole('region', { name: '其他信息' }))
    await user.type(custom.getByRole('textbox', { name: '名称' }), 'Relationship')
    await user.type(custom.getByRole('textbox', { name: '值' }), '3 月')
    await save()
    expect(form.getByRole('alert')).toHaveTextContent('有两个字段用了同一个名字。')
    expect(custom.getByRole('textbox', { name: '名称' })).toHaveFocus()
    await user.clear(custom.getByRole('textbox', { name: '名称' }))
    await user.type(custom.getByRole('textbox', { name: '名称' }), 'Birthday')

    await user.click(form.getByRole('combobox', { name: '隐私等级' }))
    await user.click(await screen.findByRole('option', { name: 'L2 高' }))
    await save()
    const person = await personPage('周 然')
    expectNoDialog()
    await waitFor(() => expect(screen.getByRole('region', { name: '周 然' })).toHaveFocus())
    expect(person.getByText('又名 小周')).toBeInTheDocument()
    expect(personNamed(world, '周 然')).toMatchObject({
      aliases: ['小周'],
      attributes: { relationship: '室友', birthday: '3 月' },
      origin: 'user',
      privacy: { level: PrivacyLevel.L2, basis: 'user' },
    })
  })

  test('is dropped with escape, but not by a click beside the dialog', async () => {
    const view = await openSocial()
    const form = await create(view)
    await view.user.type(form.getByRole('textbox', { name: '名称' }), '周 然')
    fireEvent.pointerDown(document.body)
    fireEvent.click(document.body)
    expect(form.getByRole('textbox', { name: '名称' })).toHaveValue('周 然')
    await view.user.keyboard('{Escape}')
    await waitFor(expectNoDialog)
    expect(personNamed(view.world, '周 然')).toBeUndefined()
  })
})

describe('editing', () => {
  test('writes only what changed, and shows the earlier version afterwards', async () => {
    const view = await openSocial()
    const { user } = view
    const { person, form } = await edit(view, /米娅.*合作者/, '米娅')
    // 编辑期间别处又记下了一个称呼：只改了信息的保存不能把它冲掉。
    await call(PeopleService.method.updatePerson, { id: personNamed(view.world, '米娅').id, aliases: { values: ['Mia'] } })
    await user.clear(form.getByRole('textbox', { name: '职务' }))
    await user.type(form.getByRole('textbox', { name: '所在地' }), '京都')
    await user.click(form.getByRole('button', { name: '保存' }))
    await waitFor(expectNoDialog)
    expect(await person.findByText('京都')).toBeInTheDocument()
    expect(personNamed(view.world, '米娅')).toMatchObject({ aliases: ['Mia'], attributes: { relationship: 'Lumen 的合作者', location: '京都' } })
    expect(person.queryByText('Android 开发')).toBeNull()
    expect(await person.findByRole('button', { name: '档案的修改记录 · 2 次' })).toBeInTheDocument()
  })

  test('without a change leaves no trace', async () => {
    const view = await openSocial()
    const { person, form } = await edit(view, /米娅.*合作者/, '米娅')
    await view.user.click(form.getByRole('button', { name: '保存' }))
    await waitFor(expectNoDialog)
    expect(view.world.store.personRevisions.size).toBe(1)
    // 焦点回到打开它的按钮。
    await waitFor(() => expect(person.getByRole('button', { name: '编辑' })).toHaveFocus())
  })

  test('keeps the draft when the Hub refuses it, with the reason', async () => {
    const view = await openSocial()
    const { user, world } = view
    const { form } = await edit(view, /佐藤 诚/, '佐藤 诚')
    // 后面几个"名称"是自己起名的那几项。
    const name = form.getAllByRole('textbox', { name: '名称' })[0]!
    fireEvent.change(name, { target: { value: '长'.repeat(200) } })
    const [first] = form.getAllByRole('textbox', { name: '别名' })
    await user.click(form.getAllByRole('button', { name: '删除这个别名' })[0]!)
    expect(first).not.toBeInTheDocument()
    await user.click(form.getByRole('button', { name: '保存' }))
    expect(await form.findByRole('alert')).toHaveTextContent('名称或别名太长了，请控制在 120 个字以内。')
    expect(name).toHaveValue('长'.repeat(200))
    expect(form.getAllByRole('textbox', { name: '别名' }).map((field) => (field as HTMLInputElement).value)).toEqual(['佐藤老师', 'Sato Makoto'])

    fireEvent.change(name, { target: { value: '佐藤' } })
    expect(form.queryByRole('alert')).toBeNull()
    await user.click(form.getByRole('button', { name: '保存' }))
    expect(await personPage('佐藤')).toBeDefined()
    // 界面给出了整份别名，所以原来的名称不会自动变成别名。
    expect(personNamed(world, '佐藤').aliases).toEqual(['佐藤老师', 'Sato Makoto'])
  })

  test('leaves the name of a merged profile alone and says how to remove it; the aliases it brought can go', async () => {
    const view = await openSocial({}, (world) =>
      call(PeopleService.method.mergePeople, { keepingId: personNamed(world, '林 悠').id, mergingId: personNamed(world, '佐藤 诚').id }),
    )
    const { user } = view
    const { person, form } = await edit(view, /林 悠/, '林 悠')
    const aliases = () => form.getAllByRole<HTMLInputElement>('textbox', { name: '别名' }).map(({ value, disabled }) => (disabled ? `${value} *` : value))
    await waitFor(() => expect(aliases()).toEqual(['小林', '佐藤 诚 *', '佐藤教授', '佐藤老师', 'Sato Makoto']))
    expect(form.getByText('并入的档案的名称始终是别名（佐藤 诚）。要去掉，请撤销那次合并。')).toBeInTheDocument()
    const remove = (index: number) => form.getAllByRole('button', { name: '删除这个别名' })[index]!
    expect(remove(1)).toBeDisabled()
    await user.click(remove(2))
    await user.click(remove(0))
    expect(aliases()).toEqual(['佐藤 诚 *', '佐藤老师', 'Sato Makoto'])
    await user.click(form.getByRole('button', { name: '保存' }))
    await waitFor(expectNoDialog)
    expect(await person.findByText('又名 佐藤 诚、佐藤老师、Sato Makoto')).toBeInTheDocument()
  })

  test('cannot be left halfway while it is being saved', async () => {
    const view = await openSocial()
    const { user, world } = view
    const { form } = await edit(view, /米娅.*合作者/, '米娅')
    await user.type(form.getByRole('textbox', { name: '所在地' }), '京都')
    world.options.delay = 200
    await user.click(form.getByRole('button', { name: '保存' }))
    expect(form.getByRole('button', { name: '保存' })).toBeDisabled()
    expect(form.getByRole('button', { name: '取消' })).toBeDisabled()
    await user.keyboard('{Escape}')
    expect(screen.getByRole('dialog', { name: '编辑人物' })).toBeInTheDocument()
    await waitFor(expectNoDialog)
    expect(personNamed(world, '米娅').attributes['location']).toBe('京都')
  })
})

test('return saves from a field with several lines; shift starts a new line and the input method keeps its return', async () => {
  const view = await openSocial()
  const { user, world } = view
  const { form } = await edit(view, /米娅.*合作者/, '米娅')
  const note = form.getByRole('textbox', { name: '备注' })
  await user.type(note, '周三有空{Shift>}{Enter}{/Shift}周四没空')
  expect(note).toHaveValue('周三有空\n周四没空')
  fireEvent.keyDown(note, { key: 'Enter', keyCode: 229 })
  expect(form.getByRole('button', { name: '保存' })).toBeEnabled()
  await user.type(note, '{Enter}')
  await waitFor(expectNoDialog)
  expect(personNamed(world, '米娅').attributes['note']).toBe('周三有空\n周四没空')
})
