// Mid-body abort client (no external deps).
//
// Each request:
//   1. opens a fresh TCP socket (agent: false, connection: close)
//   2. awaits response headers
//   3. reads between 256 and 1280 bytes of the body
//   4. calls req.destroy() → RSTs the socket mid-RSC-body
//
// That's the race window the Node 22 web-streams regression needs:
// the server has chunks queued for transform via process.nextTick, the
// client disconnects, the TransformStream's controller moves to errored,
// and when the tick fires it throws:
//   TypeError: controller[kState].transformAlgorithm is not a function

import { request } from 'node:http'
import { URL as URLp } from 'node:url'

const URL_ = process.argv[2]
const TOTAL = Number(process.argv[3] ?? 400)
const CONC = Number(process.argv[4] ?? 50)
if (!URL_) {
  console.error('usage: node abort-client.mjs <url> [total=400] [concurrency=50]')
  process.exit(2)
}
const u = new URLp(URL_)

let hdr = 0
let killed = 0
let errored = 0

function one() {
  return new Promise((resolve) => {
    let resolved = false
    const finish = (kind) => {
      if (resolved) return
      resolved = true
      if (kind === 'killed') killed++
      else if (kind === 'hdr-no-kill') hdr++
      else errored++
      resolve()
    }
    const req = request(
      {
        hostname: u.hostname,
        port: u.port,
        path: u.pathname + u.search,
        method: 'GET',
        agent: false,
        headers: { accept: 'text/html,*/*;q=0.9', connection: 'close' },
      },
      (res) => {
        hdr++
        let bytes = 0
        const target = 256 + Math.floor(Math.random() * 1024)
        res.on('data', (chunk) => {
          bytes += chunk.length
          if (bytes >= target) {
            try { req.destroy() } catch {}
            try { res.destroy() } catch {}
            finish('killed')
          }
        })
        res.on('end', () => finish('hdr-no-kill'))
        res.on('error', () => finish('err'))
      },
    )
    req.setTimeout(5000, () => { try { req.destroy() } catch {}; finish('err') })
    req.on('error', () => finish('err'))
    req.end()
  })
}

const q = Array.from({ length: TOTAL }, (_, i) => i)
async function worker() {
  while (q.length) {
    q.pop()
    await one()
  }
}

await Promise.all(Array.from({ length: CONC }, () => worker()))
console.log(JSON.stringify({ url: URL_, total: TOTAL, hdr, killed, errored }))
