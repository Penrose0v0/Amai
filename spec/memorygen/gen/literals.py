#!/usr/bin/env python3
"""从 Sources/AmaiMemoryAgent/*.swift（不含 ShadowReconciliation.swift）里静态提取给模型看的文字。

    python3 spec/memorygen/gen/literals.py <仓库根目录> <输出目录>

写出两个文件：

- rejections.jsonl：每个 `WriteRejection("code", …)` 一行 `{file, line, code, template}`。`template` 是说明的字面量，
  `\\(…)` 插值换成 `{}`，多行字符串按 Swift 的规则展开，用 `+` 相接的字面量接起来；说明不是字符串字面量（例如调用另一个函数）时为 null。
- literals.jsonl：每个含非 ASCII 字符的字符串字面量一行 `{file, line, fragments}`。`fragments` 是按插值切开的静态片段
  （空片段去掉）。不含注释，不含日志语句（`logger.x(…)` / `log.x(…)`）里的字面量。插值里嵌套的字面量单独成行。

只做词法分析：注释、字符串字面量（单行、多行、带 `#` 的原始字符串）、括号的配对。Swift 的字符串规则：

- 多行字符串的内容从开头的三个引号之后的下一行开始，到结尾的三个引号之前的换行为止（不含这个换行）；
  结尾引号前的空白是缩进，从每一行开头去掉；
- 行尾的 `\\`（原始字符串里是 `\\#`）把这一行与下一行接起来，不产生换行；
- 转义：`\\n \\t \\r \\0 \\\\ \\" \\' \\u{…}`；`\\(` 开始插值，到配对的 `)` 为止。

输出是确定的：文件按名称排序，条目按出现的位置。
"""
import json
import os
import re
import sys

SIMPLE_ESCAPES = {"n": "\n", "t": "\t", "r": "\r", "0": "\0", "\\": "\\", '"': '"', "'": "'"}
LOG_CALLEE = re.compile(r"(?:^|[^\w.])(?:logger|log)\.\w+\s*$")


class Literal:
    def __init__(self, line, parts, logged):
        self.line = line
        # parts：str 是静态片段，None 是一处插值。相邻的静态片段已经合并。
        self.parts = parts
        self.logged = logged

    @property
    def fragments(self):
        return [p for p in self.parts if p]

    @property
    def template(self):
        return "".join("{}" if p is None else p for p in self.parts)


class Scanner:
    def __init__(self, text):
        self.text = text
        self.literals = []
        # 每个字面量在源码里的范围 (start, end) → Literal，供 WriteRejection 的参数解析使用。
        self.spans = {}
        self.comments = []

    def line_of(self, pos):
        return self.text.count("\n", 0, pos) + 1

    def scan(self):
        self.code(0, len(self.text), top=True, logged=False)
        self.literals.sort(key=lambda lit: lit.start)
        return self.literals

    def skip_comment(self, i):
        text = self.text
        if text.startswith("//", i):
            end = text.find("\n", i)
            return len(text) if end < 0 else end
        if text.startswith("/*", i):
            depth, i = 1, i + 2
            while i < len(text) and depth:
                if text.startswith("/*", i):
                    depth, i = depth + 1, i + 2
                elif text.startswith("*/", i):
                    depth, i = depth - 1, i + 2
                else:
                    i += 1
            return i
        return None

    def string_start(self, i):
        """i 处是不是一个字符串字面量的开头；是则返回 (井号数, 是否多行, 内容起点)。"""
        text = self.text
        j = i
        while j < len(text) and text[j] == "#":
            j += 1
        hashes = j - i
        if j >= len(text) or text[j] != '"':
            return None
        if hashes and i > 0 and (text[i - 1].isalnum() or text[i - 1] == "_"):
            return None
        if text.startswith('"""', j):
            return hashes, True, j + 3
        return hashes, False, j + 1

    def code(self, i, end, top, logged):
        """扫描一段代码，直到 end 或（top 为假时）配对的右括号。返回停下的位置（右括号之后）。"""
        text = self.text
        stack = []  # 每个左括号是否属于日志调用
        while i < end:
            skipped = self.skip_comment(i)
            if skipped is not None:
                self.comments.append((i, skipped))
                i = skipped
                continue
            start = self.string_start(i)
            if start is not None:
                inside_log = logged or any(stack)
                i = self.string(i, start, inside_log)
                continue
            c = text[i]
            if c == "(":
                # 调用的名字：左括号之前同一条语句里的文字。
                head = text[max(0, i - 80):i]
                stack.append(bool(LOG_CALLEE.search(head)))
            elif c == ")":
                if not stack:
                    if not top:
                        return i + 1
                else:
                    stack.pop()
            i += 1
        return i

    def string(self, begin, start, logged):
        text = self.text
        hashes, multiline, i = start
        leader = "\\" + "#" * hashes
        closer = ('"""' if multiline else '"') + "#" * hashes
        # 先按原样收集：字符串是静态文字，None 是一处插值，("newline",) 与 ("join",) 是多行字符串里的换行与续行。
        pieces = []
        buffer = []

        def flush():
            if buffer:
                pieces.append("".join(buffer))
                buffer.clear()

        if multiline:
            newline = text.find("\n", i)
            assert text[i:newline].strip() == "", f"line {self.line_of(begin)}: text after opening quotes"
            i = newline + 1
        while True:
            assert i < len(text), f"line {self.line_of(begin)}: unterminated string"
            if text.startswith(closer, i):
                i += len(closer)
                break
            if text.startswith(leader, i):
                j = i + len(leader)
                c = text[j]
                if c == "(":
                    flush()
                    j = self.code(j + 1, len(text), top=False, logged=logged)
                    pieces.append(None)
                    i = j
                    continue
                if c == "u":
                    close = text.index("}", j)
                    buffer.append(chr(int(text[j + 2:close], 16)))
                    i = close + 1
                    continue
                if c in SIMPLE_ESCAPES:
                    buffer.append(SIMPLE_ESCAPES[c])
                    i = j + 1
                    continue
                if multiline:
                    # 行尾的续行：反斜杠后只有空白，然后换行。
                    newline = text.find("\n", j)
                    if text[j:newline].strip(" \t") == "":
                        flush()
                        pieces.append(("join",))
                        i = newline + 1
                        continue
                raise AssertionError(f"line {self.line_of(i)}: unknown escape {text[i:j + 1]!r}")
            if multiline and text[i] == "\n":
                flush()
                pieces.append(("newline",))
                i += 1
                continue
            assert multiline or text[i] != "\n", f"line {self.line_of(begin)}: newline in single-line string"
            buffer.append(text[i])
            i += 1
        flush()

        if multiline:
            pieces = self.unindent(pieces, begin)
        parts = []
        for piece in pieces:
            if piece is None:
                parts.append(None)
            elif parts and parts[-1] is not None:
                parts[-1] += piece
            else:
                parts.append(piece)
        literal = Literal(self.line_of(begin), parts, logged)
        literal.start, literal.end = begin, i
        self.literals.append(literal)
        self.spans[begin] = literal
        return i

    def unindent(self, pieces, begin):
        """多行字符串：去掉每行的缩进、结尾引号所在的那一行，处理续行。"""
        # 切成行。
        lines, joins = [[]], []
        for piece in pieces:
            if piece == ("newline",):
                joins.append(False)
                lines.append([])
            elif piece == ("join",):
                joins.append(True)
                lines.append([])
            else:
                lines[-1].append(piece)
        last = lines.pop()
        assert all(isinstance(p, str) and p.strip(" \t") == "" for p in last), \
            f"line {self.line_of(begin)}: text before closing quotes"
        indent = "".join(last)
        # 最后一行之前的那个换行不属于内容；如果它是续行，Swift 不允许（这里不会出现）。
        assert joins and joins.pop() is False, f"line {self.line_of(begin)}: bad end of multi-line string"
        result = []
        for index, line in enumerate(lines):
            if line and isinstance(line[0], str):
                if line[0].startswith(indent):
                    line[0] = line[0][len(indent):]
                else:
                    assert "".join(p for p in line if isinstance(p, str)).strip() == "", \
                        f"line {self.line_of(begin)}: insufficient indentation"
                    line[0] = ""
            elif line:
                assert indent == "", f"line {self.line_of(begin)}: interpolation before indentation"
            result.extend(line)
            if index < len(lines) - 1 and not joins[index]:
                result.append("\n")
        return result


def rejections(scanner):
    """`WriteRejection(` 之后的头两个参数：代码与说明。"""
    text = scanner.text
    for match in re.finditer(r"\bWriteRejection\(", text):
        if any(start <= match.start() < end for start, end in scanner.comments):
            continue
        i = match.end()
        i = skip_space(text, i)
        code = scanner.spans.get(i)
        if code is None or None in code.parts:
            # 第一个参数不是字面量（类型声明、带标签的初始化）：不是一条拒绝。
            continue
        i = skip_space(text, code.end)
        if text[i] != ",":
            continue
        i = skip_space(text, i + 1)
        message = scanner.spans.get(i)
        template = None
        if message is not None:
            # 说明是一个字面量，或几个字面量用 `+` 相接（后面直接是右括号或下一个参数）时才算模板。
            template = message.template
            tail = skip_space(text, message.end)
            while text[tail] == "+":
                more = scanner.spans.get(skip_space(text, tail + 1))
                if more is None:
                    break
                template += more.template
                tail = skip_space(text, more.end)
            if text[tail] not in "),":
                template = None
        yield scanner.line_of(match.start()), code.template, template


def skip_space(text, i):
    while i < len(text) and text[i] in " \t\r\n":
        i += 1
    return i


def main():
    repo, out = sys.argv[1], sys.argv[2]
    source_dir = os.path.join(repo, "Sources", "AmaiMemoryAgent")
    files = sorted(f for f in os.listdir(source_dir) if f.endswith(".swift") and f != "ShadowReconciliation.swift")
    literal_lines, rejection_lines = [], []
    for name in files:
        with open(os.path.join(source_dir, name), encoding="utf-8") as handle:
            text = handle.read()
        scanner = Scanner(text)
        literals = scanner.scan()
        for literal in literals:
            fragments = literal.fragments
            if literal.logged or all(f.isascii() for f in fragments):
                continue
            literal_lines.append({"file": name, "line": literal.line, "fragments": fragments})
        for line, code, template in rejections(scanner):
            rejection_lines.append({"file": name, "line": line, "code": code, "template": template})
    os.makedirs(out, exist_ok=True)
    for filename, rows in (("literals.jsonl", literal_lines), ("rejections.jsonl", rejection_lines)):
        with open(os.path.join(out, filename), "w", encoding="utf-8") as handle:
            for row in rows:
                handle.write(json.dumps(row, ensure_ascii=False, sort_keys=True) + "\n")
        print(f"{filename}: {len(rows)}")


if __name__ == "__main__":
    main()
