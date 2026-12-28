#!/usr/bin/env python3
"""中英两份脚本逐行对应检查。用法：parity.py 中文版 英文版

规则（行号一一对应）：
  1. 行数相同；同一行要么都是注释，要么都不是。
  2. 引号和 heredoc 之外的代码必须逐字相同。
  3. 中文版里不含中文的字符串必须逐字相同（只放过开头的对齐空格）。
  4. 含中文的字符串可以翻译，但里面的变量、命令替换、printf 占位符必须是同一组（允许换顺序）；
     ${x:-默认值} / ${x:+文字} / echo 文字 里的中文同样算文案。
"""
import re
import sys

HEREDOC = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_]\w*)\1")
SPEC = re.compile(r"%-?\d*(?:\.\d+)?[sdqx%]")


def skip_sq(s, i):
    return s.index("'", i + 1) + 1


def skip_dq(s, i):
    i += 1
    while s[i] != '"':
        if s[i] == "\\":
            i += 2
        elif s[i] == "$" and s[i + 1] in "({":
            i = skip_exp(s, i)
        else:
            i += 1
    return i + 1


def skip_exp(s, i):
    """i 指向 $( 或 ${，返回配对括号之后的位置"""
    op = s[i + 1]
    cl = ")" if op == "(" else "}"
    i += 2
    depth = 1
    while depth:
        c = s[i]
        if c == "\\":
            i += 2
        elif c == "'" and op == "(":
            i = skip_sq(s, i)
        elif c == '"':
            i = skip_dq(s, i)
        elif c == "$" and s[i + 1] in "({":
            i = skip_exp(s, i)
        else:
            depth += (c == op) - (c == cl)
            i += 1
    return i


def lex(s):
    """→ {行号: [(类型, 文本)]}，类型：code / # / dq / sq / here（可展开）/ hereq（不展开）"""
    out = {}
    line, i, buf, pending = 1, 0, "", []

    def emit(kind, text):
        nonlocal line
        for n, part in enumerate(text.split("\n")):
            line += n > 0
            out.setdefault(line, []).append((kind, part))

    def flush():
        nonlocal buf
        if buf:
            out.setdefault(line, []).append(("code", buf))
            buf = ""

    while i < len(s):
        c = s[i]
        if c == "\n":
            flush()
            line += 1
            i += 1
            for quoted, word in pending:
                while True:
                    j = s.index("\n", i)
                    body = s[i:j]
                    if body == word:
                        out.setdefault(line, []).append(("code", body))
                    else:
                        out.setdefault(line, []).append(("hereq" if quoted else "here", body))
                    line += 1
                    i = j + 1
                    if body == word:
                        break
            pending = []
        elif c == "\\":
            buf += s[i:i + 2]
            line_inc = s[i + 1] == "\n"
            if line_inc:
                buf = buf[:-1]
                flush()
                line += 1
            i += 2
        elif c == "#" and (i == 0 or s[i - 1] in " \t\n;"):
            flush()
            j = s.index("\n", i)
            out.setdefault(line, []).append(("#", ""))
            i = j
        elif c == "'":
            flush()
            j = skip_sq(s, i)
            emit("sq", s[i:j])
            i = j
        elif c == '"':
            flush()
            j = skip_dq(s, i)
            emit("dq", s[i:j])
            i = j
        elif c == "$" and s[i + 1] == "{":
            j = skip_exp(s, i)
            buf += s[i:j]
            i = j
        elif s.startswith("<<<", i):
            buf += "<<<"
            i += 3
        elif s.startswith("<<", i) and HEREDOC.match(s, i):
            m = HEREDOC.match(s, i)
            pending.append((bool(m.group(1)), m.group(2)))
            buf += m.group(0)
            i = m.end()
        else:
            buf += c
            i += 1
    flush()
    return out


def strip_text(code):
    """命令替换里嵌套的字符串：去掉文字，只留变量"""
    r, i = "", 0
    while i < len(code):
        if code[i] == "'":
            i = skip_sq(code, i)
            r += "''"
        elif code[i] == '"':
            j = skip_dq(code, i)
            r += '"' + " ".join(expansions(code[i + 1:j - 1])) + '"'
            i = j
        elif code[i] == "\\":
            r += code[i:i + 2]
            i += 2
        else:
            r += code[i]
            i += 1
    return r


def expansions(t):
    r, i = [], 0
    while i < len(t):
        if t[i] == "\\":
            i += 2
        elif t[i] == "$" and i + 1 < len(t) and t[i + 1] in "({":
            try:
                j = skip_exp(t, i)
            except (IndexError, ValueError):  # 跨行的展开被按行切开了：剩下的整段逐字比较
                r.append(t[i:])
                break
            r.append("$" + t[i + 1] + strip_text(t[i + 2:j - 1]) + t[j - 1])
            i = j
        elif t[i] == "$" and (m := re.match(r"\$(\w+|[#@*?!$-])", t[i:])):
            r.append(m.group(0))
            i += m.end()
        else:
            i += 1
    return sorted(r)


def has_cjk(t):
    return any("\u2e80" <= c <= "\u9fff" or "\uff00" <= c <= "\uffef" or c in "·→“”…–≈" for c in t)


def features(kind, t):
    specs = sorted(SPEC.findall(t))
    if kind in ("dq", "here"):
        return expansions(t.strip('"') if kind == "dq" else t), specs
    # 单引号里可能是 awk 程序：双引号之外是代码，必须相同；纯文字则只比占位符
    outside = re.sub(r'"(?:\\.|[^"\\])*"', '""', t)
    return ("" if has_cjk(outside) else outside), specs


def reduce_text(x):
    """去掉展开式里的文案：${x:-文字} ${x:+文字} 只留其中的变量，echo 后的裸字去掉"""
    m = re.match(r"\$\{([^:}]+:[-+])(.*)\}$", x, re.S)
    if m:
        return "${" + m.group(1) + " ".join(expansions(m.group(2))) + "}"
    return re.sub(r"\becho [^\s;|&)]+", "echo", x)


def same_exps(a, b):
    """逐个比较展开式；只有中文版那一个里含中文时才忽略文案"""
    return len(a) == len(b) and all(
        x == y or (has_cjk(x) and reduce_text(x) == reduce_text(y)) for x, y in zip(a, b))


def compare(z, e):
    if [k for k, _ in z] != [k for k, _ in e]:
        return "结构不同（代码 / 字符串 / 注释的排列不一致）"
    for (k, a), (_, b) in zip(z, e):
        if k == "#" or a == b:
            continue
        if k == "code" or not has_cjk(a):
            if k == "dq" and re.sub(r'^"\s*', "", a) == re.sub(r'^"\s*', "", b):
                continue
            return f"应逐字相同\n        中：{a.strip()[:160]}\n        英：{b.strip()[:160]}"
        (xa, sa), (xb, sb) = features(k, a), features(k, b)
        if k in ("dq", "here"):
            same = same_exps(xa, xb)
        else:
            same = xa in ("", xb)  # xa 为空 = 纯文字，只比占位符
        if not same or sa != sb:
            return f"变量或占位符不一致\n        中：{xa} {sa}\n        英：{xb} {sb}"
    return ""


def main():
    zh, en = (open(p, encoding="utf-8").read() for p in sys.argv[1:3])
    bad = 0
    nz, ne = zh.count("\n"), en.count("\n")
    if nz != ne:
        print(f"FAIL  parity | 行数不同：中文版 {nz}，英文版 {ne}")
        bad += 1
    lz, le = lex(zh), lex(en)
    for n in range(1, max(nz, ne) + 1):
        why = compare(lz.get(n, []), le.get(n, []))
        if why:
            bad += 1
            if bad <= 30:
                print(f"FAIL  parity | 第 {n} 行：{why}")
    left = [n for n, l in enumerate(en.split("\n"), 1) if re.search("[\u4e00-\u9fff]", l)]
    if left:
        bad += 1
        print(f"FAIL  parity | 英文版残留中文：第 {left[:10]} 行")
    if bad:
        print(f"      共 {bad} 处不一致")
        return 1
    print(f"PASS  parity | {nz} 行逐行对应")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as ex:  # 解析失败属于测试自身的问题，不能算成"不一致"
        print(f"ERROR parity | 解析失败：{type(ex).__name__}: {ex}")
        sys.exit(2)
