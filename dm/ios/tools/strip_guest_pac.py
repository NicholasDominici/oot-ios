#!/usr/bin/env python3
"""Strip ARMv8.3-A hardware PAC instructions from embedded Switch 2 (__dm*x0/__dm*x1)
guest code sections in a linked iOS Mach-O binary before code signing.

iOS randomizes hardware APIAKey/APIBKey/APGAKey on every process launch, so guest
code compiled with Switch 2 (Ounce / SDK 22) PAC fails authentication across
cold-boot save-state loads (e.g., nn::os::SwitchToFiber pacga check).
"""
import struct
import sys

NOP = 0xD503201F
RET = 0xD65F03C0

HINT_PAC = {
    0xD503233F, 0xD503237F, 0xD50323BF, 0xD50323FF,  # paciasp/pacibsp/autiasp/autibsp
    0xD503231F, 0xD503235F, 0xD503239F, 0xD50323DF,  # paciaz/pacibz/autiaz/autibz
    0xD503211F, 0xD503215F, 0xD503219F, 0xD50321DF,  # pacia1716/pacib1716/autia1716/autib1716
    0xD50320FF,                                        # xpaclri
}


def strip_binary(path: str) -> int:
    data = bytearray(open(path, "rb").read())
    magic, _, _, _, ncmds, _, _, _ = struct.unpack_from("<IIIIIIII", data, 0)
    if magic != 0xFEEDFACF:
        raise ValueError(f"{path}: not a 64-bit Mach-O ({magic:#x})")

    off = 32
    total = 0
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == 0x19:  # LC_SEGMENT_64
            _, _, _, _, _, _, nsects, _ = struct.unpack_from("<QQQQIIII", data, off + 24)
            soff = off + 72
            for _ in range(nsects):
                sectname = data[soff : soff + 16].split(b"\0", 1)[0].decode("ascii", "ignore")
                s_segname = data[soff + 16 : soff + 32].split(b"\0", 1)[0].decode("ascii", "ignore")
                _, s_size, s_offset, *_ = struct.unpack_from("<QQIIIIIIII", data, soff + 32)
                soff += 80
                if s_segname == "__TEXT" and sectname.startswith("__dm") and (
                    sectname.endswith("x0") or sectname.endswith("x1")
                ):
                    sec_patched = 0
                    for pos in range(s_offset, s_offset + s_size, 4):
                        insn = struct.unpack_from("<I", data, pos)[0]
                        repl = None
                        if insn in HINT_PAC:
                            repl = NOP
                        elif insn in (0xD65F0BFF, 0xD65F0FFF):  # retaa / retab
                            repl = RET
                        elif (insn & 0xFFFFC000) == 0xDAC10000 or (insn & 0xFFFFFBE0) == 0xDAC143E0:
                            repl = NOP
                        elif (insn & 0xFFE0FC00) == 0x9AC03000:  # pacga Xd, Xn, Xm -> eor Xd, Xn, Xm
                            rm = (insn >> 16) & 31
                            rn = (insn >> 5) & 31
                            rd = insn & 31
                            if rm == 31:
                                raise ValueError(f"Unsupported PACGA with SP at {pos:#x}")
                            repl = 0xCA000000 | (rm << 16) | (rn << 5) | rd
                        if repl is not None:
                            struct.pack_into("<I", data, pos, repl)
                            sec_patched += 1
                    if sec_patched:
                        print(f"  {s_segname},{sectname}: stripped {sec_patched} PAC insns")
                    total += sec_patched
        off += cmdsize

    open(path, "wb").write(data)
    print(f"Total guest PAC instructions stripped: {total}")
    return total


if __name__ == "__main__":
    if len(sys.argv) != 2:
        print(f"Usage: {sys.argv[0]} <path/to/DmIOS>", file=sys.stderr)
        sys.exit(2)
    strip_binary(sys.argv[1])
