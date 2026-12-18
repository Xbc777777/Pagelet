#!/usr/bin/env python3
"""本地 xtool 打包后运行：把新 SDK 拆出的 SwiftUICore/_AVKit_SwiftUI
由 LC_LOAD_DYLIB 改为 LC_LOAD_WEAK_DYLIB，否则 iOS 16 闪退
(Library not loaded: SwiftUICore)。-weak_framework 直链会被 ld 拒绝
(not an allowed client)，只能改 load command。改完再 zsign adhoc 签名。
用法: weak-link-patch.py <Payload/Fuye.app/Fuye>"""
import struct, sys
path = sys.argv[1]
data = bytearray(open(path, 'rb').read())
ncmds, = struct.unpack_from('<I', data, 16)
off = 32
for _ in range(ncmds):
    cmd, size = struct.unpack_from('<II', data, off)
    if cmd == 0xc:
        nameoff, = struct.unpack_from('<I', data, off + 8)
        end = data.index(b'\0', off + nameoff)
        name = data[off + nameoff:end].decode()
        if any(k in name for k in ('SwiftUICore', '_AVKit_SwiftUI')):
            struct.pack_into('<I', data, off, 0x80000018)
            print('weak:', name)
    off += size
open(path, 'wb').write(data)
