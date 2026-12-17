#!/usr/bin/env bash
# Maintainers only. The escript embeds the checked-in, tree-shaken ESM build.
set -euo pipefail
cd "$(dirname "$0")/.."
assets="$PWD/presentation/norn/yggdrasil/assets"
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
cd "$temp"
npm install --ignore-scripts --no-audit --no-fund --no-save three@0.186.1 esbuild@0.28.2
cat >exports.js <<'JS'
export {
  AdditiveBlending, BufferGeometry, CanvasTexture, CatmullRomCurve3, Color,
  DoubleSide, Float32BufferAttribute, Group, LineBasicMaterial, LineSegments,
  Mesh, MeshBasicMaterial, OctahedronGeometry, OrthographicCamera, Points,
  PointsMaterial, RingGeometry, Scene, Sprite, SpriteMaterial, TubeGeometry,
  Vector3, WebGLRenderer
} from 'three'
JS
node_modules/.bin/esbuild exports.js --bundle --format=esm --minify \
  --legal-comments=inline --outfile="$assets/three.min.js"
cp node_modules/three/LICENSE "$assets/THREE-LICENSE"
sha256sum "$assets/three.min.js"
