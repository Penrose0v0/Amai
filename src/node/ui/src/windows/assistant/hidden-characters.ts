/**
 * 看不见的字符：控制字符、改变书写方向的、零宽的、私有与未分配的、行与段落分隔符，以及各种填充符。
 * 换行与制表符是排版；U+FE0F 只是让表情符号显示成彩色，很常见。
 */
const HIDDEN = /(?!\n|\t|\uFE0F)[\p{C}\p{Zl}\p{Zp}\p{Default_Ignorable_Code_Point}]/gu

/** 用户照着它决定批不批准，不能有看不见的内容：写成 `\u{…}`。已经写成这样的不会再变。 */
export function showingHiddenCharacters(text: string): string {
  return text.replace(HIDDEN, (character) => `\\u{${character.codePointAt(0)!.toString(16)}}`)
}
