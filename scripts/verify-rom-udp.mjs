/**
 * 卡带通道验收（UDP 5992）—— **纯 Node，不需要 Chrome**。
 *
 *   node desktop-runtime/scripts/verify-rom-udp.mjs
 *
 * 它加载 `verify-nes-bridge.mjs`（桌面壳 Rust 后端的 Node 复刻），然后用**真 UDP socket**
 * 从"手机那一侧"推一盘 g2048 上去，一路验到：
 *   起端口 → BEGIN → 1200B 分片 + ack → END → 落盘 → 列表 → 读回逐字节相同 → 删除。
 *
 * 能覆盖什么：
 *   ✔ 协议段数/字段序（BEGIN 必须 5 段、DATA 是 `seq off` 顺序）
 *   ✔ ack 与 END 的回执格式、整文件 CRC32
 *   ✔ 落盘五步（半截 `.part` 不进列表）
 *   ✔ `rom_list` 的并列编码、`rom_load` 的 base64、`rom_delete`
 *   ✔ 缺片时 `ROM END err missing <n> <seq,...>` 的分支
 *
 * 不能覆盖什么（要靠真壳 + 真手机）：
 *   ✘ Rust 那份实现的真实行为（这里跑的是 Node 复刻；Rust 侧靠 `cargo test rom::`）
 *   ✘ 页面拿到卡带后的开局（那条在 `verify/scenario-desktop.json` 里，要 headless Chrome）
 */
import { createSocket } from 'node:dgram'
import { readFileSync } from 'node:fs'
import path from 'node:path'

import { invoke, putRomUdp } from './verify-nes-bridge.mjs'

const ROM = path.resolve(
  import.meta.dirname,
  '..',
  '..',
  'EsApp',
  'esapp-nes',
  'verify',
  'g2048.nes'
)

let pass = 0
let fail = 0
function ok(name, cond, detail) {
  if (cond) {
    pass += 1
    console.log(`  ✔ ${name}`)
  } else {
    fail += 1
    console.log(`  ✘ ${name}${detail === undefined ? '' : ' — ' + detail}`)
  }
}
function eq(name, got, want) {
  ok(name, got === want, `实际 ${JSON.stringify(got)} / 期望 ${JSON.stringify(want)}`)
}

/** 单独发一条 PING（putRomUdp 不带这个），验 `ROM PONG <ver> idle|busy` */
function ping(port) {
  return new Promise((resolve) => {
    const c = createSocket('udp4')
    const timer = setTimeout(() => {
      try {
        c.close()
      } catch (_e) {
        /* ignore */
      }
      resolve('')
    }, 1500)
    c.on('message', (b) => {
      clearTimeout(timer)
      try {
        c.close()
      } catch (_e) {
        /* ignore */
      }
      resolve(b.toString('utf8').trim())
    })
    c.send('NESR PING\n', port, '127.0.0.1')
  })
}

async function main() {
  const src = readFileSync(ROM)

  console.log('\n[1] 起端口')
  const info = await invoke('rom_start', { port: 5992 })
  ok('rom_start 返回 ok', !!info.ok, info.error)
  ok('端口在 5992..6001', info.port >= 5992 && info.port <= 6001, info.port)
  ok('落盘目录在 /roms 下', /roms$/.test(info.dir), info.dir)

  const pong = await ping(info.port)
  ok('PING → ROM PONG', /^ROM PONG \d+ (idle|busy)$/.test(pong), pong)
  ok('空闲态报 idle', /idle$/.test(pong), pong)

  console.log('\n[2] 推一盘（真分片 + 真等 ack）')
  const up = await putRomUdp({ file: ROM })
  eq('回落 ROM END ok', /^ROM END ok [0-9a-f]{8}$/.test(up.endReply), true)
  eq('分片数 = ceil(24592/1200)', up.chunks, Math.ceil(src.length / 1200))
  ok('每个分片都等到 ack', up.replies >= up.chunks + 2, `回执 ${up.replies} 条`)

  console.log('\n[3] rom_stats 记账')
  const st = await invoke('rom_stats')
  eq('hasSession 归零（已收完）', st.hasSession, false)
  eq('doneName 是归一后的名字', st.doneName, 'g2048.nes')
  eq('doneSize = 源文件大小', st.doneSize, src.length)
  /* END 回执里是 8 位小写 hex、**没有 0x 前缀** —— 别在这加前缀去比 */
  eq('doneCrc 与 END 回执一致', st.doneCrc.toString(16).padStart(8, '0'), up.endReply.split(' ').pop())
  ok('recv 有计数', st.recv > 0, st.recv)
  eq('bad 为 0（协议段数没错）', st.bad, 0)

  console.log('\n[4] rom_list（并列编码 + count 是总数）')
  const list = await invoke('rom_list', { offset: 0, limit: 0 })
  ok('count ≥ 1', list.count >= 1, list.count)
  ok('names 里有 g2048.nes', list.names.split('|').includes('g2048.nes'), list.names)
  const idx = list.names.split('|').indexOf('g2048.nes')
  eq('sizes 同步位置', Number(list.sizes.split('|')[idx]), src.length)
  eq('crcs 同步位置就是那盘 CRC', Number(list.crcs.split('|')[idx]), st.doneCrc)
  eq('四列长度一致', new Set([
    list.names.split('|').length,
    list.sizes.split('|').length,
    list.crcs.split('|').length,
    list.mtimes.split('|').length,
  ]).size, 1)

  console.log('\n[5] rom_load 读回逐字节相同')
  const b64 = await invoke('rom_load', { name: 'g2048.nes' })
  const back = Buffer.from(b64, 'base64')
  eq('长度相同', back.length, src.length)
  ok('逐字节相同', back.equals(src))

  console.log('\n[6] 缺片分支（漏发第 0、3 片）')
  const partial = await putRomUdp({ file: ROM, loseSeqs: [0, 3] })
  eq('回 err missing', /^ROM END err missing 2 /.test(partial.endReply), true)
  ok('缺失清单是 `0,3`', /missing 2 0,3$/.test(partial.endReply), partial.endReply)

  console.log('\n[7] 落盘纪律：目录里没有 .part')
  const st2 = await invoke('rom_stats')
  const after = await invoke('rom_list', { offset: 0, limit: 0 })
  ok('列表里没有 .part', !after.names.includes('.part'), after.names)
  ok('第二步那盘还在（缺片的重推没毁掉旧文件）', after.names.split('|').includes('g2048.nes'))

  console.log('\n[8] rom_delete')
  const del = await invoke('rom_delete', { name: 'g2048.nes' })
  eq('删除返回 true', del, true)
  const empty = await invoke('rom_list', { offset: 0, limit: 0 })
  ok('列表里没了', !empty.names.split('|').includes('g2048.nes'), empty.names)
  const del2 = await invoke('rom_delete', { name: 'g2048.nes' })
  eq('重复删除返回 false（幂等）', del2, false)

  console.log('\n[9] rom_stop')
  const stopped = await invoke('rom_stop')
  eq('stop 返回 true', stopped, true)
  eq('再查 running=false', (await invoke('rom_stats')).running, false)

  void st2
  console.log(`\n${fail === 0 ? '✅' : '❌'} ${pass} passed, ${fail} failed\n`)
  if (fail > 0) process.exit(1)
}

main().catch((e) => {
  console.error('\n❌ 验收中断:', e && e.message ? e.message : e)
  process.exit(1)
})
