// Optional artwork regeneration only. Node 22+, Python 3 and librsvg on Linux.
// Run from the repository root. Only trusted, reviewed artwork belongs here.
import { readFileSync, writeFileSync } from 'node:fs'
import { runInNewContext } from 'node:vm'
import { execFileSync } from 'node:child_process'
import { deflateSync, crc32 } from 'node:zlib'

const source = readFileSync('design/vector/index.html', 'utf8').split('<script>')[1]
const { mark, P } = runInNewContext(source.split(',$=')[0] + ';({mark,P})')
const width = 160, height = 108
const raster = `
import ctypes as c
import sys
import tempfile
f = tempfile.NamedTemporaryFile(suffix=".svg")
f.write(sys.stdin.buffer.read())
f.flush()
r = c.CDLL("librsvg-2.so.2")
g = c.CDLL("libgdk_pixbuf-2.0.so.0")
r.rsvg_pixbuf_from_file_at_size.restype = c.c_void_p
g.gdk_pixbuf_get_pixels.restype = c.c_void_p
p = c.c_void_p(r.rsvg_pixbuf_from_file_at_size(f.name.encode(), 160, 108, None))
assert p and g.gdk_pixbuf_get_rowstride(p) == 640 and g.gdk_pixbuf_get_height(p) == 108
sys.stdout.buffer.write(c.string_at(g.gdk_pixbuf_get_pixels(p), 640*108))
`
const be = n => { const b = Buffer.alloc(4); b.writeUInt32BE(n); return b }
const chunk = (type, data) => {
  const body = Buffer.concat([Buffer.from(type), data])
  return Buffer.concat([be(data.length), body, be(crc32(body))])
}
// Index 0 is transparent. The client replaces the RGB entries in PLTE.
const colors = ['000000','c0caf5','9299bb','616685','0e0f15','ffb42e','10151f','ffcf79','e0e6fa']
const palette = colors.map(hex => Buffer.from(hex, 'hex'))
function png(t) {
  const svg = mark(t, P['tokyo-night']).replace('<svg ', '<svg width="160" height="108" ')
  const rgba = execFileSync('python3', ['-c', raster], {input: svg})
  const rows = Buffer.alloc(height * (width + 1))
  for (let i = 0; i < width * height; i++) {
    if (rgba[4*i + 3] < 96) continue
    let best = Infinity
    for (let k = 1; k < colors.length; k++) {
      let d = 0
      for (let c = 0; c < 3; c++) d += (rgba[4*i+c] - palette[k][c])**2
      if (d < best) {
        best = d
        rows[1 + i + Math.floor(i / width)] = k
      }
    }
  }
  return Buffer.concat([Buffer.from('89504e470d0a1a0a','hex'),
    chunk('IHDR', Buffer.from([0,0,0,width,0,0,0,height,8,3,0,0,0])),
    chunk('PLTE', Buffer.concat(palette)), chunk('tRNS', Buffer.from([0])),
    chunk('IDAT', deflateSync(rows,{level:9})), chunk('IEND', Buffer.alloc(0))])
}
const frames = Array.from({length:18},(_,i) => png((i+1)*50))
if (frames.some(frame => frame.length > 2800)) throw Error('Frame exceeds one graphics packet')
writeFileSync('src/vector.frames', frames.map(f => f.toString('base64')).join('\n') + '\n')
