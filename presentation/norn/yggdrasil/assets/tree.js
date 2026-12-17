import * as T from './three.min.js'
import { raven } from './raven.js'

const $ = (s) => document.querySelector(s)
const slots = [
  [-0.45, -2.15, 1],
  [-4.65, 0.62, 0.68],
  [4.57, 1.05, 0.65],
  [0.55, 3.98, 0.88],
  [-2.78, 3.14, 0.1],
  [3.23, 3.38, 0.52],
  [-4.14, -2.43, 0.2],
  [4.3, -2.4, 0.35],
]

// The geometry and random seed are independent of discovery and polling.
// Only the lanterns and their threads change when a session opens or closes.
export function grove(select, unavailable) {
  const canvas = $('#world'),
    scene = new T.Scene(),
    tree = new T.Group()
  const camera = new T.OrthographicCamera(-8, 8, 7, -7, 0.1, 100)
  camera.position.z = 30
  scene.add(tree)
  const context = canvas.getContext('webgl2', {
    alpha: true,
    antialias: true,
    powerPreference: 'low-power',
  })
  if (!context) throw new Error('3D unavailable')
  const gl = new T.WebGLRenderer({ canvas, context, alpha: true })
  gl.setPixelRatio(Math.min(devicePixelRatio, 1.65))
  const rings = $('#rings')
  for (let i = 0; i < 120; i++) {
    const b = document.createElement('i')
    b.style.transform = 'rotate(' + i * 3 + 'deg) translateY(var(--radius))'
    rings.append(b)
  }
  let seed = 20261216
  const rand = () => (seed = (Math.imul(1664525, seed) + 1013904223) >>> 0) / 4294967296
  const drift = (n = 1) => (rand() - 0.5) * 2 * n
  const V = (x, y, z) => new T.Vector3(x, y, z),
    C = (s) => new T.Color(s)
  const wood = [],
    bark = [],
    points = [],
    lights = [],
    leaves = [],
    shades = []
  function line(a, b, color, end = color) {
    wood.push(...a.toArray(), ...b.toArray())
    bark.push(...color.toArray(), ...end.toArray())
  }
  function speck(p, c) {
    points.push(...p.toArray())
    lights.push(...c.toArray())
  }
  function shape(vertices, colors) {
    const g = new T.BufferGeometry()
    g.setAttribute('position', new T.Float32BufferAttribute(vertices, 3))
    g.setAttribute('color', new T.Float32BufferAttribute(colors, 3))
    return g
  }
  function leaf(p, c, scale = 1) {
    const v = V(drift(0.077), drift(0.1), drift(0.045)).multiplyScalar(scale),
      side = V(-v.y, v.x, v.z).multiplyScalar(0.35)
    leaves.push(
      ...p.clone().add(v).toArray(),
      ...p.clone().sub(v).toArray(),
      ...p.clone().add(side).toArray(),
    )
    shades.push(...c.toArray(), ...c.toArray(), ...c.toArray())
  }
  const gold = ['#d4a052', '#ffd98c', '#c18a48', '#98703c', '#ffe5aa', '#b4a166', '#8a904e']
  const teal = ['#85d5cd', '#4ba2a0', '#829688', '#2e888b', '#d4d9a0']
  function twig(start, a, len, depth, cool, splay = 0.6) {
    const ink = C(
      (cool ? teal : gold)[Math.floor(rand() * (cool ? teal : gold).length)],
    ).multiplyScalar(0.33 + rand() * 0.55)
    let last = start
    for (let j = 0; j < 4; j++) {
      a += drift(0.25)
      const next = last
        .clone()
        .add(V(Math.cos(a), Math.sin(a), drift(0.65)).multiplyScalar(len / 4))
      line(last, next, ink)
      if (depth <= 1) {
        for (let k = 0; k < 4; k++) {
          const p = next.clone().add(V(drift(0.17), drift(0.12), drift(0.3)))
          const c = C(
            (cool ? teal : gold)[Math.floor(rand() * (cool ? teal : gold).length)],
          ).multiplyScalar(0.14 + rand() ** 2 * 1.06)
          leaf(p, c)
          if (rand() < 0.3) speck(p, c)
        }
      }
      last = next
    }
    if (depth > 0) {
      twig(last, a + rand() * splay, len * (0.51 + rand() * 0.28), depth - 1, cool)
      twig(last, a - 0.11 - rand() * splay, len * (0.46 + rand() * 0.36), depth - 1, cool)
    }
  }
  // Sweeping, tapered boughs made of interlaced copper and blue filaments.
  function bough(coords, radius, count, root = false) {
    const curve = new T.CatmullRomCurve3(coords.map((q) => V(...q)))
    for (let k = 0; k < count; k++) {
      const phase = rand() * 6.28,
        twist = drift(3) + 5,
        dist = (0.32 + rand() * 0.74) * radius
      const color = C(
        root
          ? ['#42828c', '#478e9a', '#2c595c', '#c3965d', '#72afad'][k % 5]
          : ['#d5a96c', '#8c6844', '#5d4834', '#dab473', '#f1d284', '#386169'][k % 6],
      )
      color.multiplyScalar(0.13 + rand() ** 2 * 0.85)
      let last
      for (let n = 0; n <= 65; n++) {
        const t = n / 65,
          p = curve.getPoint(t),
          v = curve.getTangent(t),
          r = dist * (1 - t) ** 0.8
        const theta = phase + t * twist + Math.sin(t * 10) * 0.27
        p.addScaledVector(V(v.y, -v.x, 0).normalize(), r * Math.sin(theta))
        p.z += r * Math.cos(theta)
        if (last) line(last, p, color)
        last = p
      }
    }
    return curve
  }
  const paths = [
    [
      [0, -3.85, 0],
      [-0.45, -2.95, 0],
      [0.1, -1.25, 0.08],
      [-0.25, 0.15, 0.14],
      [0.28, 1.4, 0],
      [0.02, 2.66, -0.45],
      [0.9, 4.48, -0.15],
      [0.2, 5.5, -0.4],
    ],
    [
      [-0.27, -2.4, 0],
      [0.24, -1.03, 0],
      [-0.35, 0.26, 0.1],
      [-2.1, 1.25, 0],
      [-3.14, 1.97, 0.05],
      [-4.65, 1.76, 0.68],
      [-5.6, 2.29, 0.43],
    ],
    [
      [-0.1, -2.6, 0],
      [-0.26, -1.15, 0.2],
      [0.45, 0.05, 0.1],
      [2.15, 0.78, 0],
      [3.07, 1.97, 0.32],
      [4.57, 2.28, 0.65],
      [5.62, 2.78, 0.55],
    ],
    [
      [0.04, -0.9, -0.1],
      [-0.6, 1.28, -0.13],
      [-1.76, 2.59, -0.18],
      [-2.1, 3.78, 0],
      [-3.33, 4.35, -0.73],
    ],
    [
      [-0.14, 0.1, -0.06],
      [0.97, 1.7, 0.1],
      [2.1, 2.34, 0.44],
      [2.88, 3.8, 0.3],
      [3.82, 4.3, 0.76],
    ],
    [
      [-0.08, -1.3, -0.38],
      [-1.66, 0.02, -0.32],
      [-3.42, 0.06, -0.6],
      [-5.1, -0.46, -0.4],
      [-6.18, 0.25, -0.35],
    ],
    [
      [0.12, -1.04, -0.06],
      [1.62, -0.14, -0.1],
      [3.4, -0.2, -0.6],
      [5.54, 0.49, -0.49],
      [6.23, 0.27, 0],
    ],
    [
      [-0.14, 1.75, 0.1],
      [-0.7, 3.22, 0],
      [-0.06, 4.84, 0.19],
      [0.55, 5.12, 0.88],
      [1.95, 5.33, 0.33],
    ],
  ]
  paths.forEach((path, i) => {
    const curve = bough(path, [0.64, 0.355, 0.37, 0.19, 0.22, 0.16, 0.13, 0.12][i], i ? 20 : 50)
    const n = i ? 19 : 10
    for (let k = 0; k < n; k++) {
      const t = 0.35 + rand() * 0.65,
        p = curve.getPoint(t),
        v = curve.getTangent(t)
      const a = Math.atan2(v.y, v.x) + drift(1.18)
      twig(p, a, 0.31 + rand() * 0.48, 3, i === 5 || i === 6 || rand() < 0.15)
    }
  })
  for (let i = 0; i < 38; i++) {
    const a = rand() * 6.28,
      dx = Math.cos(a),
      dz = Math.sin(a),
      r = 1.1 + rand() * 4.3
    const end = -4.3 - rand() * 1.68
    const path = [
      [-0.26, -2.7, 0],
      [dx * 0.74, -3.54, dz * 0.67],
      [dx * (r * 0.56), -4.02 + drift(0.33), dz * r * 0.48],
      [dx * r * 0.78 + drift(0.6), end + 0.34, dz * r * 0.67],
      [dx * r + drift(0.4), end, dz * r],
    ]
    const c = bough(path, 0.055 + rand() * 0.14, 6, true)
    for (let j = 0; j < 10; j++) {
      let p = c.getPoint(0.35 + rand() * 0.65)
      for (let k = 0; k < 7; k++) {
        const next = p
          .clone()
          .add(V(dx * rand() * 0.105 + drift(0.08), -rand() * 0.115, drift(0.09)))
        line(p, next, C('#3e7880').multiplyScalar(rand() * 0.78))
        p = next
      }
      speck(p, C('#8ed7cd').multiplyScalar(rand()))
    }
  }
  // A constellation behind the tree and suspended lanterns.
  for (let i = 0; i < 1900; i++)
    speck(
      V(drift(15), drift(9), -6 - rand() * 5),
      C(i % 7 ? '#a3d2ea' : '#fff1bd').multiplyScalar(rand() ** 4),
    )
  const pad = document.createElement('canvas')
  pad.width = pad.height = 128
  const pen = pad.getContext('2d'),
    light = pen.createRadialGradient(64, 64, 0, 64, 64, 64)
  for (const [at, opacity] of [
    [0, 1],
    [0.11, 0.58],
    [0.35, 0.15],
    [0.7, 0.035],
    [1, 0],
  ])
    light.addColorStop(at, 'rgba(255,255,255,' + opacity + ')')
  pen.fillStyle = light
  pen.fillRect(0, 0, 128, 128)
  const halo = new T.CanvasTexture(pad)
  function glow(p, color, size, strength, group = tree) {
    const g = new T.Sprite(
      new T.SpriteMaterial({
        map: halo,
        color,
        transparent: true,
        opacity: strength,
        depthWrite: false,
        blending: T.AdditiveBlending,
      }),
    )
    g.scale.setScalar(size)
    g.position.copy(p)
    group.add(g)
    return g
  }
  for (let i = 0; i < 95; i++) {
    const p = V(drift(8), drift(6), drift(3))
    glow(p, i % 4 ? '#eebb78' : '#9be6ed', 0.07 + rand() * 0.24, 0.66)
  }
  tree.add(
    new T.LineSegments(
      shape(wood, bark),
      new T.LineBasicMaterial({ vertexColors: true, transparent: true, opacity: 0.87 }),
    ),
  )
  tree.add(
    new T.Mesh(
      shape(leaves, shades),
      new T.MeshBasicMaterial({ side: T.DoubleSide, vertexColors: true }),
    ),
  )
  tree.add(
    new T.Points(
      shape(points, lights),
      new T.PointsMaterial({ size: 0.032, vertexColors: true, transparent: true, opacity: 0.86 }),
    ),
  )
  const driftCloud = new T.Points(
    shape(points.slice(0, 1200), lights.slice(0, 1200)),
    new T.PointsMaterial({
      size: 0.041,
      vertexColors: true,
      transparent: true,
      opacity: 0.82,
      blending: T.AdditiveBlending,
    }),
  )
  tree.add(driftCloud)

  const lanterns = new T.Group()
  tree.add(lanterns)
  const nodes = $('#nodes'),
    pages = $('#pages')
  let items = [],
    chosen = null,
    entries = [],
    signature = '',
    shown = false,
    playing = false,
    moment = null
  let y = 0,
    x = 0,
    start = null,
    w = 0,
    h = 0,
    unit = 1,
    t = 0,
    last = 0,
    frameID = 0
  const pinPosition = new T.Vector3()

  function build(visible) {
    const focused = document.activeElement?.dataset.session
    const previous = new Set(entries.map((e) => e.id))
    lanterns.traverse((o) => {
      o.geometry?.dispose()
      o.material?.dispose()
    })
    lanterns.clear()
    nodes.replaceChildren()
    entries = visible.map((session, i) => {
      const pt = V(...slots[i])
      pt.z += 1.75
      const gem = new T.Group()
      gem.position.copy(pt)
      lanterns.add(gem)
      const crystal = new T.Mesh(new T.OctahedronGeometry(0.175), new T.MeshBasicMaterial())
      crystal.scale.y = 1.55
      gem.add(crystal)
      const cage = new T.Mesh(
        new T.OctahedronGeometry(0.29),
        new T.MeshBasicMaterial({ color: '#ffdb90', wireframe: true }),
      )
      cage.scale.y = 1.56
      gem.add(cage)
      const aura = glow(pt, '#fff', 2.1, 0.72, lanterns)
      const ring = new T.Mesh(
        new T.RingGeometry(0.55, 0.563, 64),
        new T.MeshBasicMaterial({ color: '#ffdd9e', side: T.DoubleSide }),
      )
      ring.position.copy(pt)
      lanterns.add(ring)
      const anchor = pt.clone().add(V(0, 1.12, -1.75))
      lanterns.add(
        new T.LineSegments(
          new T.BufferGeometry().setFromPoints([anchor, pt]),
          new T.LineBasicMaterial({ color: '#eace9a', transparent: true, opacity: 0.82 }),
        ),
      )
      glow(anchor, '#ffdd97', 0.5, 0.85, lanterns)
      const tag = document.createElement('button'),
        label = document.createElement('span'),
        dot = document.createElement('i')
      dot.className = 'dot'
      tag.className = 'tag'
      tag.dataset.session = session.id
      tag.append(dot, label)
      tag.onclick = () => select(session.id)
      nodes.append(tag)
      if (focused === session.id) tag.focus({ preventScroll: true })
      const born = previous.size && !previous.has(session.id) && playing ? t : -1
      return { id: session.id, tag, label, gem, crystal, ring, aura, born }
    })
    entries.forEach((entry, i) => {
      const parent = entries.find((e) => e.id === visible[i].parent)
      if (!parent || parent === entry) return
      const from = parent.gem.position,
        to = entry.gem.position
      const side = Math.sign(to.x)
      const points =
        parent === entries[0] && i <= 2
          ? [
              from,
              V(0.05, -0.82, 2.4),
              V(side * 1.72, 0.5, 2.55),
              V(to.x * 0.75, to.y + 0.72, 2.5),
              to,
            ]
          : [
              from,
              V(from.x * 0.72, from.y + 0.66, 2.45),
              V((to.x + from.x) * 0.38, (to.y + from.y) * 0.5 + 0.95, 2.65),
              V(to.x * 0.85, to.y + 0.69, 2.48),
              to,
            ]
      entry.parent = parent.id
      entry.thread = new T.CatmullRomCurve3(points)
      const bridge = visible[i].relation === 'handoff'
      const geometry = new T.TubeGeometry(entry.thread, 60, 0.016, 5, false)
      if (bridge) {
        const rainbow = []
        for (let n = 0; n < geometry.attributes.position.count; n++) {
          const hue = 0.53 + Math.sin(n * 0.018) * 0.26
          rainbow.push(...C('#fff').setHSL(hue, 0.8, 0.7).toArray())
        }
        geometry.setAttribute('color', new T.Float32BufferAttribute(rainbow, 3))
      }
      entry.link = new T.Mesh(
        geometry,
        new T.MeshBasicMaterial({
          color: bridge ? '#fff' : '#f9dea3',
          vertexColors: bridge,
          transparent: true,
          opacity: 0.87,
        }),
      )
      lanterns.add(entry.link)
      entry.spark = glow(from, bridge ? '#b8ebff' : '#ffda88', 0.84, 0.98, lanterns)
    })
  }

  function layout() {
    // Keep controls readable at narrow widths. Both matching session arrows
    // and the grouped list can navigate the entire directory.
    const perPage = w < 680 ? 4 : 8
    const offset =
      Math.floor(
        Math.max(
          0,
          items.findIndex((s) => s.id === chosen),
        ) / perPage,
      ) * perPage
    const visible = items.slice(offset, offset + perPage)
    const next = JSON.stringify(visible.map((s) => [s.id, s.parent, s.relation]))
    if (next !== signature) {
      build(visible)
      signature = next
    }
    nodes.style.setProperty(
      '--label-width',
      Math.max(
        visible.length > 4 ? 48 : 64,
        Math.min(155, (visible.length > 4 ? 2.52 : 4.15) * unit - (w < 680 ? 30 : 43)),
      ) + 'px',
    )
    pages.hidden = items.length <= perPage
    pages.textContent = offset + 1 + '–' + (offset + visible.length) + ' of ' + items.length + ' →'
    pages.onclick = () => select(items[(offset + perPage) % items.length].id)
    $('#drag').hidden = !pages.hidden && w < 510
    entries.forEach((e, i) => {
      const session = visible[i]
      const tone = moment?.id === session.id ? moment.tone : session.tone
      e.label.textContent = session.label
      e.tag.title = session.label
      e.tag.setAttribute('aria-label', session.label + ', ' + session.state)
      e.tag.setAttribute('aria-pressed', String(e.id === chosen))
      e.tag.dataset.status = session.status
      e.tag.style.setProperty('--tone', tone)
      e.crystal.material.color.set(tone)
      e.aura.material.color.set(tone)
      e.ring.visible = e.id === chosen
      e.flying = moment?.id === e.id ? moment.delegate : session.delegating
      if (e.flying && !e.raven)
        e.raven = raven(lanterns, e.gem.position, e.gem.position.x > 0 ? 1 : -1)
      e.reverse = session.merged > 0
      if (e.link) {
        e.link.visible = e.spark.visible = e.id === chosen || e.parent === chosen
        if (e.reverse) e.link.material.color.set('#95dfdf')
      }
    })
  }

  function frame(dt = 0) {
    if (!shown || !w || !h) return
    tree.rotation.y = y + Math.sin(t * 0.18) * 0.055
    tree.rotation.x = x
    driftCloud.rotation.y = t * 0.08
    driftCloud.position.y = Math.sin(t * 0.35) * 0.17
    entries.forEach((s, i) => {
      s.gem.rotation.y = t * 0.62 + i
      s.raven?.(s.flying, playing, t, dt)
      s.aura.material.opacity = (chosen === s.id ? 0.95 : 0.58) + Math.sin(t * 2 + i) * 0.12
      const progress = playing && s.born >= 0 ? Math.min(1, (t - s.born) * 1.7) : 1
      s.gem.scale.setScalar(0.05 + 0.95 * progress)
      if (s.thread && s.link.visible) {
        const fraction = moment?.id === s.id ? moment.fraction : (0.42 + t * 0.19) % 1
        s.spark.position.copy(s.thread.getPoint(s.reverse ? 1 - fraction : fraction))
        const length = s.link.geometry.index.count
        s.link.geometry.setDrawRange(0, 3 * Math.floor((progress * length) / 3))
      }
    })
    gl.render(scene, camera)
    const pad = Math.min(104, w * 0.128)
    entries.forEach((s) => {
      const p = s.gem.getWorldPosition(pinPosition).project(camera)
      s.tag.style.left = Math.min(w - pad, Math.max(pad, w * 0.5 * (1 + p.x))) + 'px'
      s.tag.style.top = h * 0.5 * (1 - p.y) + Math.max(36, unit * 0.97) + 'px'
    })
  }
  function resize() {
    w = $('#scene').clientWidth
    h = $('#scene').clientHeight
    if (!w || !h) return
    unit = Math.min(w / 16, h / 14.75)
    nodes.style.setProperty('--drop', Math.max(36, unit * 0.97) + 'px')
    camera.left = (-0.5 * w) / unit
    camera.right = -camera.left
    camera.top = (0.5 * h) / unit
    camera.bottom = -camera.top
    camera.updateProjectionMatrix()
    rings.style.width = unit * 12.65 + 'px'
    rings.style.setProperty('--radius', -unit * 6.325 + 'px')
    gl.setSize(w, h, false)
    layout()
    frame()
  }
  function loop(now) {
    frameID = 0
    if (!playing || !shown || document.hidden) return
    if (now - last >= 33) {
      const dt = Math.min(0.1, (now - last) / 1000)
      t += dt
      last = now
      frame(dt)
    }
    frameID = requestAnimationFrame(loop)
  }
  function animate() {
    if (playing && shown && !document.hidden) {
      if (!frameID) frameID = requestAnimationFrame(loop)
    } else {
      cancelAnimationFrame(frameID)
      frameID = 0
    }
  }
  canvas.onpointerdown = (e) => {
    canvas.setPointerCapture(e.pointerId)
    start = [e.clientX, e.clientY, y, x]
  }
  canvas.onpointermove = (e) => {
    if (!start) return
    const limit = entries.length > 4 ? 0.32 : 0.52
    y = Math.max(-limit, Math.min(limit, start[2] + (e.clientX - start[0]) * 0.004))
    x = Math.max(-0.18, Math.min(0.18, start[3] + (e.clientY - start[1]) * 0.003))
    frame()
  }
  canvas.onlostpointercapture = () => (start = null)
  document.addEventListener('visibilitychange', animate)
  const observer = new ResizeObserver(resize)
  observer.observe($('#scene'))
  canvas.addEventListener(
    'webglcontextlost',
    () => {
      shown = false
      animate()
      observer.disconnect()
      document.removeEventListener('visibilitychange', animate)
      unavailable()
    },
    { once: true },
  )
  resize()
  return (rows, active, view, motion, replay) => {
    items = rows
    chosen = active
    shown = view
    playing = motion
    moment = replay
    if (shown) {
      layout()
      frame()
    }
    animate()
  }
}
