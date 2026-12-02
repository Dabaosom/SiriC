import sys, io, lzma, gzip, struct, tarfile

path = sys.argv[1]
data = open(path, "rb").read()
assert data[:8] == b"!<arch>\n", "not ar"

off = 8
members = {}
while off + 60 <= len(data):
    hdr = data[off:off+60]
    name = hdr[0:16].decode("ascii", "replace").strip()
    size = int(hdr[48:58].decode("ascii").strip())
    body = data[off+60:off+60+size]
    members[name.rstrip("/")] = body
    off += 60 + size + (size % 2)

print("members:", list(members))
target = None
for k in members:
    if k.startswith("data.tar"):
        target = k
        break
print("data member:", target)

raw = members[target]
if target.endswith(".xz"):
    raw = lzma.decompress(raw)
elif target.endswith(".gz"):
    raw = gzip.decompress(raw)
elif target.endswith(".zst"):
    try:
        import zstandard
        raw = zstandard.ZstdDecompressor().decompress(raw, max_output_size=1 << 26)
    except Exception as e:
        print("zst fail", e); sys.exit(1)

tf = tarfile.open(fileobj=io.BytesIO(raw))
for m in tf.getmembers():
    if m.name.endswith(".dylib"):
        blob = tf.extractfile(m).read()
        magic = struct.unpack("<I", blob[:4])[0]
        cputype, cpusubtype = struct.unpack("<ii", blob[4:12])
        filetype, ncmds = struct.unpack("<II", blob[12:20])
        print(f"\n{m.name} size={len(blob)}")
        print(f"  magic=0x{magic:08x} cputype={cputype} cpusubtype=0x{cpusubtype & 0xffffffff:08x} filetype={filetype} ncmds={ncmds}")
        # 列出 LC_LOAD_DYLIB / LC_RPATH
        o = 32
        for _ in range(ncmds):
            cmd, cmdsize = struct.unpack("<II", blob[o:o+8])
            if cmd in (0xc, 0x8000001c, 0x1c, 0x8000001f, 0x80000022, 0x80000023):
                soff = struct.unpack("<I", blob[o+8:o+12])[0]
                s = blob[o+soff:o+cmdsize].split(b"\0")[0].decode("utf-8", "replace")
                print(f"  cmd=0x{cmd:x} {s}")
            o += cmdsize
