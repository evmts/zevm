#!/usr/bin/env node
// Reports the oldest glibc that can load an x86-64 ELF file, and marks version
// needs that only weak symbols use as weak (VER_FLG_WEAK). glibc's loader
// then binds those symbols to NULL on an older libc instead of refusing the
// whole file. Strong needs are never touched.
//
//   node glibc-floor.mjs report <elf>
//   node glibc-floor.mjs weaken <in> <out>
//   node glibc-floor.mjs pretend-missing <in> <out> GLIBC_2.30
//       Test aid: renames one need to a version no glibc defines, so the
//       host's own loader behaves as an older libc would for it.
import { readFileSync, writeFileSync } from 'node:fs'
import { pathToFileURL } from 'node:url'

const DYNSYM = 11
const GNU_VERNEED = 0x6ffffffe
const GNU_VERSYM = 0x6fffffff
const VER_FLG_WEAK = 2
const STB_WEAK = 2

function elfHash(name) {
  let h = 0
  for (const byte of Buffer.from(name)) {
    h = ((h << 4) >>> 0) + byte
    const g = h & 0xf0000000
    if (g) h ^= g >>> 24
    h = (h & ~g) >>> 0
  }
  return h
}

export function versionNeeds(elf) {
  if (elf.readUInt32BE(0) !== 0x7f454c46 || elf[4] !== 2 || elf[5] !== 1 || elf.readUInt16LE(18) !== 62) {
    throw new Error('not a little-endian x86-64 ELF file')
  }
  const table = Number(elf.readBigUInt64LE(40))
  const entry = elf.readUInt16LE(58)
  const sections = Array.from({ length: elf.readUInt16LE(60) }, (_, i) => {
    const at = table + i * entry
    return {
      type: elf.readUInt32LE(at + 4), offset: Number(elf.readBigUInt64LE(at + 24)),
      size: Number(elf.readBigUInt64LE(at + 32)), link: elf.readUInt32LE(at + 40), info: elf.readUInt32LE(at + 44),
    }
  })
  const symbols = sections.find((s) => s.type === DYNSYM)
  const versym = sections.find((s) => s.type === GNU_VERSYM)
  const verneed = sections.find((s) => s.type === GNU_VERNEED)
  if (!symbols || !versym || !verneed) return []
  const strings = sections[verneed.link].offset
  const text = (at) => elf.toString('latin1', strings + at, elf.indexOf(0, strings + at))

  const users = new Map() // version index -> importing symbols
  for (let i = 0; i < symbols.size / 24; i++) {
    const at = symbols.offset + i * 24
    if (elf.readUInt16LE(at + 6) !== 0) continue // defined here
    const index = elf.readUInt16LE(versym.offset + i * 2) & 0x7fff
    if (index < 2) continue
    if (!users.has(index)) users.set(index, [])
    users.get(index).push({ name: text(elf.readUInt32LE(at)), weak: elf[at + 4] >> 4 === STB_WEAK })
  }

  const needs = []
  let at = verneed.offset
  for (let n = 0; n < verneed.info; n++) {
    let aux = at + elf.readUInt32LE(at + 8)
    for (let k = 0; k < elf.readUInt16LE(at + 2); k++) {
      needs.push({
        file: text(elf.readUInt32LE(at + 4)), version: text(elf.readUInt32LE(aux + 8)),
        optional: (elf.readUInt16LE(aux + 4) & VER_FLG_WEAK) !== 0,
        symbols: users.get(elf.readUInt16LE(aux + 6)) ?? [],
        hashAt: aux, flagsAt: aux + 4, nameAt: strings + elf.readUInt32LE(aux + 8),
      })
      aux += elf.readUInt32LE(aux + 12)
    }
    at += elf.readUInt32LE(at + 12)
  }
  return needs
}

const key = (v) => v.replace('GLIBC_', '').split('.').reduce((sum, part, i) => sum + Number(part) * 1000 ** (2 - i), 0)
export function glibcFloor(needs) {
  return needs.filter((n) => !n.optional && /^GLIBC_[0-9.]+$/.test(n.version)).map((n) => n.version)
    .sort((a, b) => key(b) - key(a))[0] ?? null
}

/** Returns a patched copy plus the versions it relaxed. */
export function weaken(elf) {
  const out = Buffer.from(elf)
  const relaxed = []
  for (const need of versionNeeds(out)) {
    if (need.optional || need.symbols.length === 0 || need.symbols.some((s) => !s.weak)) continue
    out.writeUInt16LE(out.readUInt16LE(need.flagsAt) | VER_FLG_WEAK, need.flagsAt)
    relaxed.push(need.version)
  }
  return { elf: out, relaxed }
}

export function pretendMissing(elf, version) {
  const out = Buffer.from(elf)
  const need = versionNeeds(out).find((n) => n.version === version)
  if (!need) throw new Error(`${version} is not needed by this file`)
  const fake = version.replace('GLIBC_2', 'GLIBC_9')
  out.write(fake, need.nameAt, 'latin1')
  out.writeUInt32LE(elfHash(fake), need.hashAt)
  return out
}

function main([command, input, output, version]) {
  const elf = readFileSync(input)
  if (command === 'report') {
    const needs = versionNeeds(elf)
    for (const n of needs) {
      const names = n.symbols.map((s) => s.name + (s.weak ? ' (weak)' : '')).slice(0, 4).join(', ')
      console.log(`${n.version.padEnd(14)} ${n.optional ? 'optional' : 'required'}  ${names}${n.symbols.length > 4 ? ', ...' : ''}`)
    }
    console.log(`floor: ${glibcFloor(needs)}`)
  } else if (command === 'weaken') {
    const result = weaken(elf)
    writeFileSync(output, result.elf)
    console.log(`relaxed ${result.relaxed.join(', ') || 'nothing'}; floor ${glibcFloor(versionNeeds(elf))} -> ${glibcFloor(versionNeeds(result.elf))}`)
  } else if (command === 'pretend-missing') {
    writeFileSync(output, pretendMissing(elf, version))
  } else {
    throw new Error('usage: glibc-floor.mjs report|weaken|pretend-missing <in> [out] [version]')
  }
}
if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) main(process.argv.slice(2))
