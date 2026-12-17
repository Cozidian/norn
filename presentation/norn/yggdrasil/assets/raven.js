import * as T from './three.min.js'

// A folded raven for one in-flight delegate. The two wings pivot at the
// shoulders. The path is anchored in the parent lantern's local coordinates.
export function raven(parent, origin, side) {
  const bird = new T.Group()
  parent.add(bird)
  const V = (...coords) => new T.Vector3(...coords)
  const frost = '#ace0df',
    shadow = '#0b1925',
    slate = '#274652',
    gold = '#ebc689'
  function mesh(group, triangles) {
    const points = [],
      colors = []
    for (const [color, ...vertices] of triangles) {
      for (const vertex of vertices) {
        points.push(...vertex)
        colors.push(...new T.Color(color).toArray())
      }
    }
    const geometry = new T.BufferGeometry()
    geometry.setAttribute('position', new T.Float32BufferAttribute(points, 3))
    geometry.setAttribute('color', new T.Float32BufferAttribute(colors, 3))
    group.add(
      new T.Mesh(geometry, new T.MeshBasicMaterial({ vertexColors: true, side: T.DoubleSide })),
    )
  }
  const breast = [0.19, -0.11, 0],
    neck = [0.21, 0.14, 0],
    tail = [-0.37, -0.01, 0],
    head = [0.39, 0.11, 0]
  for (const sign of [1, -1]) {
    const shoulder = [0.06, 0.025, 0.12 * sign],
      cheek = [0.32, 0.05, 0.105 * sign],
      tip = [-0.61, -0.125, 0.135 * sign]
    mesh(bird, [
      [slate, neck, shoulder, tail],
      [shadow, breast, tail, shoulder],
      [shadow, breast, cheek, shoulder],
      [slate, shoulder, neck, cheek],
      [slate, head, neck, cheek],
      [gold, head, cheek, [0.54, 0.02, 0]],
      [shadow, tail, tip, shoulder],
      [slate, tip, tail, [-0.66, -0.11, 0]],
      [gold, [0.285, 0.075, 0.11 * sign], [0.326, 0.08, 0.113 * sign], [0.31, 0.099, 0.1 * sign]],
    ])
  }
  const wings = [1, -1].map((sign) => {
    const wing = new T.Group()
    wing.position.set(0.07, 0.025, 0.08 * sign)
    wing.scale.z = sign
    bird.add(wing)
    const wrist = [0.12, 0.14, 0.48],
      elbow = [-0.25, 0.05, 0.38],
      base = [0, 0, 0]
    const triangles = [
      [slate, base, wrist, elbow],
      [shadow, base, elbow, [-0.38, 0, 0.08]],
      [frost, base, wrist, [0.084, 0.16, 0.48]],
    ]
    for (let i = 0; i < 6; i++) {
      const edge = [0.06 - 0.089 * i, 0.1 - 0.016 * i, 0.97 - i * i * 0.015]
      const root = [0.13 - 0.07 * i, 0.14 - 0.014 * i, 0.43]
      const end = [0.02 - 0.07 * i, 0.12 - 0.014 * i, 0.41]
      triangles.push(
        [i % 2 ? shadow : slate, root, end, edge],
        [i ? slate : frost, root, edge, [root[0] - 0.025, root[1] + 0.02, root[2]]],
      )
    }
    mesh(wing, triangles)
    return wing
  })
  const path = new T.CatmullRomCurve3([
    origin.clone(),
    V(origin.x + 0.6 * side, origin.y + 0.85, 3),
    V(side * 3.5, Math.max(origin.y + 1, 3.4), 3.7),
    V(5.9 * side, 4.8, 2.9),
  ])
  let phase = 0
  return (active, playing, t, dt) => {
    if (!playing) phase = active ? 1 : 0
    else phase = Math.max(0, Math.min(1, phase + dt * (active ? 0.42 : -0.62)))
    bird.visible = phase > 0
    if (!bird.visible) return
    const angle = t * 1.3,
      ratio = 0.5 - 0.5 * Math.cos(phase * Math.PI)
    bird.position.copy(path.getPoint(ratio))
    bird.position.x += Math.sin(angle) * 0.68 * ratio
    bird.position.y += Math.sin(angle * 2) * 0.25 * ratio
    bird.rotation.y = (active ? 0 : Math.PI) + (side === 1 ? 0 : Math.PI) + 0.49
    bird.rotation.x = -0.35
    bird.rotation.z = 0.12 + Math.cos(angle) * 0.15
    bird.scale.setScalar(Math.min(1.2, phase * 3))
    wings.forEach((wing, i) => (wing.rotation.x = (i ? 1 : -1) * (0.37 + 0.72 * Math.cos(t * 7.3))))
  }
}
