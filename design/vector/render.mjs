// Optional artwork regeneration only. Node 22+, Python 3 and librsvg on Linux.
// Run from the repository root. Only trusted, reviewed artwork belongs here.
import { readFileSync, writeFileSync } from 'node:fs'
import { runInNewContext } from 'node:vm'
import { execFileSync } from 'node:child_process'
import { deflateSync } from 'node:zlib'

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
// Index 0 is transparent. awl writes PLTE and the rest of the PNG itself (src/vector.zig).
// The last one is the brass ferrule, a colour of its own so that light themes can darken it.
const colors = ['000000','c0caf5','9299bb','616685','0e0f15','ffb42e','10151f','ffcf79','e0e6fa','c98a1a']
const palette = colors.map(hex => Buffer.from(hex, 'hex'))
// An edge pixel gets the half-transparent twin of its colour, so edges are smooth on any background.
const soft = {1: 10, 2: 11, 3: 12, 5: 13, 8: 10}
function image(t, small) {
  const svg = mark(t, P['tokyo-night'], small).replace(/(M95 62H105V70H95Z" fill=")[^"]*/, '$1#c98a1a').replace('<svg ', '<svg width="160" height="108" ')
  const rgba = execFileSync('python3', ['-c', raster], {input: svg})
  const rows = Buffer.alloc(height * (width + 1))
  for (let i = 0; i < width * height; i++) {
    const alpha = rgba[4*i + 3]
    if (alpha < 48) continue
    let best = Infinity
    for (let k = 1; k < colors.length; k++) {
      let d = 0
      for (let c = 0; c < 3; c++) d += (rgba[4*i+c] - palette[k][c])**2
      if (d < best) {
        best = d
        rows[1 + i + Math.floor(i / width)] = alpha < 184 && soft[k] || k
      }
    }
  }
  const data = deflateSync(rows, {level: 9})
  if (data.length > 2800) throw Error('Frame exceeds one graphics packet')
  const size = Buffer.alloc(2)
  size.writeUInt16LE(data.length)
  return Buffer.concat([size, data])
}
// 18 frames 50 ms apart, then the simplified mark for the corner of full-screen mode.
const frames = Array.from({length: 18}, (_, i) => image((i + 1) * 50, false))
writeFileSync('src/vector.frames', Buffer.concat([...frames, image(900, true)]))
