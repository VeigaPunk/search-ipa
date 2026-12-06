#!/usr/bin/env python3
"""Gives a thin arm64 Mach-O executable the Simulator's entitlement sections.

    macho-sim-entitlements.py <executable> <entitlements.plist> <entitlements.der>

The iOS Simulator does not read entitlements from an ad-hoc code signature; it reads them from the
sections `__TEXT,__entitlements` (XML plist) and `__TEXT,__ents_der` (DER), which Xcode links into
every simulator app (`Search.app-Simulated.xcent`). A device build has neither, so in the Simulator
its Keychain calls fail with -34018 ("Client has neither application-identifier nor
keychain-access-groups entitlements"). This adds the two sections to the existing `__TEXT` segment,
code untouched:

- section headers appended to the `__TEXT` load command (room comes from the header padding);
- data in the unused tail of `__TEXT` after its last section (the segment is page-rounded);
- `n_sect` of symbols in later sections shifted by two, so the symbol table stays right.

Run before `codesign` (it invalidates any signature). Fails rather than guess when the layout does
not leave room.
"""
import struct
import sys

LC_SEGMENT_64 = 0x19
LC_SYMTAB = 0x2
MH_MAGIC_64 = 0xFEEDFACF
N_TYPE = 0x0E
N_SECT = 0x0E
N_STAB = 0xE0
SECTION_64 = struct.Struct("<16s16sQQIIIIIIII")  # 80 bytes
SEGMENT_64 = struct.Struct("<II16sQQQQiiII")  # 72 bytes


def fail(message):
    sys.exit(f"macho-sim-entitlements: {message}")


def main():
    if len(sys.argv) != 4:
        fail("usage: macho-sim-entitlements.py <executable> <entitlements.plist> <entitlements.der>")
    path, xml_path, der_path = sys.argv[1:]
    data = bytearray(open(path, "rb").read())
    payloads = [(b"__entitlements", open(xml_path, "rb").read()), (b"__ents_der", open(der_path, "rb").read())]

    magic, _cpu, _sub, _filetype, ncmds, sizeofcmds, _flags, _reserved = struct.unpack_from("<IiiIIIII", data, 0)
    if magic != MH_MAGIC_64:
        fail("not a thin 64-bit little-endian Mach-O")

    text = None
    symtab = None
    section_ordinal = 0
    text_last_ordinal = None
    first_section_offset = None
    offset = 32
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, offset)
        if cmd == LC_SEGMENT_64:
            seg = SEGMENT_64.unpack_from(data, offset)
            segname, vmaddr, vmsize, fileoff, filesize, nsects = seg[2].rstrip(b"\0"), seg[3], seg[4], seg[5], seg[6], seg[9]
            sections = [SECTION_64.unpack_from(data, offset + SEGMENT_64.size + i * SECTION_64.size) for i in range(nsects)]
            for s in sections:
                if s[4] and (first_section_offset is None or s[4] < first_section_offset):
                    first_section_offset = s[4]
            section_ordinal += nsects
            if segname == b"__TEXT":
                if any(s[0].rstrip(b"\0") in (b"__entitlements", b"__ents_der") for s in sections):
                    fail("__TEXT already has entitlement sections")
                text = dict(offset=offset, vmaddr=vmaddr, vmsize=vmsize, fileoff=fileoff, filesize=filesize,
                            nsects=nsects, sections=sections)
                text_last_ordinal = section_ordinal
        elif cmd == LC_SYMTAB:
            symtab = struct.unpack_from("<IIII", data, offset + 8)
        offset += cmdsize
    if text is None or not text["sections"]:
        fail("no __TEXT segment with sections")

    # Room for two more section headers between the load commands and the first section's data.
    grow = SECTION_64.size * len(payloads)
    commands_end = 32 + sizeofcmds
    if commands_end + grow + 32 > first_section_offset:  # 32: room for codesign's LC_CODE_SIGNATURE
        fail(f"no header padding: load commands end at {commands_end}, first section at {first_section_offset}")
    if any(data[commands_end:commands_end + grow]):
        fail("the header padding after the load commands is not empty")

    # Data goes in the tail of __TEXT, after its last section, 16-byte aligned.
    last_end = max(s[2] + s[3] for s in text["sections"])
    segment_end = text["vmaddr"] + min(text["vmsize"], text["filesize"])
    cursor = (last_end + 15) & ~15
    headers = b""
    for name, payload in payloads:
        file_offset = text["fileoff"] + (cursor - text["vmaddr"])
        if cursor + len(payload) > segment_end:
            fail(f"no room at the end of __TEXT for {name.decode()} ({len(payload)} bytes)")
        if any(data[file_offset:file_offset + len(payload)]):
            fail(f"the tail of __TEXT is not empty at file offset {file_offset}")
        data[file_offset:file_offset + len(payload)] = payload
        headers += SECTION_64.pack(name.ljust(16, b"\0"), b"__TEXT".ljust(16, b"\0"), cursor, len(payload),
                                   file_offset, 4, 0, 0, 0, 0, 0, 0)
        print(f"__TEXT,{name.decode()}: {len(payload)} bytes at 0x{cursor:x} (file offset {file_offset})")
        cursor = (cursor + len(payload) + 15) & ~15

    # Insert the headers after __TEXT's last section header and shift the rest of the load commands.
    insert_at = text["offset"] + SEGMENT_64.size + text["nsects"] * SECTION_64.size
    tail = bytes(data[insert_at:commands_end])
    data[insert_at:insert_at + len(tail) + grow] = headers + tail
    struct.pack_into("<I", data, text["offset"] + 4, SEGMENT_64.size + (text["nsects"] + len(payloads)) * SECTION_64.size)
    struct.pack_into("<I", data, text["offset"] + 64, text["nsects"] + len(payloads))
    struct.pack_into("<I", data, 20, sizeofcmds + grow)

    # Sections after __TEXT's last one moved up by len(payloads) ordinals.
    shifted = 0
    if symtab is not None:
        symoff, nsyms = symtab[0], symtab[1]
        for i in range(nsyms):
            entry = symoff + i * 16
            n_type, n_sect = data[entry + 4], data[entry + 5]
            if n_sect > text_last_ordinal and (n_type & N_STAB or (n_type & N_TYPE) == N_SECT):
                if n_sect + len(payloads) > 255:
                    fail("section ordinal overflow")
                data[entry + 5] = n_sect + len(payloads)
                shifted += 1
    print(f"__TEXT: {text['nsects']} -> {text['nsects'] + len(payloads)} sections; {shifted} symbols renumbered")
    open(path, "wb").write(data)


main()
