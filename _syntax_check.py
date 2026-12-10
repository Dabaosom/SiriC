import re, os, sys

FILES = ['SBScreen.m', 'SBPage.m', 'SBRuntime.m', 'SBTouch.m', 'SiriBridge.h']
base = os.path.dirname(os.path.abspath(__file__))

def strip(src):
    out = []
    i = 0
    n = len(src)
    while i < n:
        c = src[i]
        if c == '/' and i + 1 < n and src[i+1] == '/':
            while i < n and src[i] != '\n':
                i += 1
        elif c == '/' and i + 1 < n and src[i+1] == '*':
            i += 2
            while i + 1 < n and not (src[i] == '*' and src[i+1] == '/'):
                i += 1
            i += 2
        elif c == '"' or c == "'":
            q = c
            i += 1
            while i < n:
                if src[i] == '\\':
                    i += 2
                    continue
                if src[i] == q:
                    i += 1
                    break
                i += 1
        else:
            out.append(c)
            i += 1
    return ''.join(out)

ok = True
for f in FILES:
    p = os.path.join(base, f)
    if not os.path.exists(p):
        print('MISSING', f); ok = False; continue
    src = strip(open(p, encoding='utf-8', errors='replace').read())
    pairs = {'(': ')', '{': '}', '[': ']'}
    stack = []
    line = 1
    for ch in src:
        if ch == '\n':
            line += 1
        elif ch in pairs:
            stack.append((ch, line))
        elif ch in pairs.values():
            if not stack:
                print('%s:%d extra %s' % (f, line, ch)); ok = False; break
            o, ol = stack.pop()
            if pairs[o] != ch:
                print('%s:%d mismatch %s (opened %s at %d)' % (f, line, ch, o, ol)); ok = False; break
    if stack:
        print('%s: unclosed %r at line %d' % (f, stack[-1][0], stack[-1][1])); ok = False
    if ok:
        print('ok  %-14s %d lines' % (f, src.count('\n') + 1))

# 新符号是否都在头文件里声明
hdr = open(os.path.join(base, 'SiriBridge.h'), encoding='utf-8', errors='replace').read()
need = ['SBPageSig', 'SBPageSigRaw', 'SBPageDiff', 'SBPageFront',
        'SBWaitFront', 'SBWaitStable', 'SBActChanged', 'SBHidFront', 'SBLogSync']
for s in need:
    print(('decl ok  ' if s in hdr else 'DECL MISS') + '  ' + s)
    if s not in hdr:
        ok = False

print('\nRESULT', 'PASS' if ok else 'FAIL')