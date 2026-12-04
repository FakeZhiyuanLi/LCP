#!/bin/zsh
# Rebuilds the bundled MathJax for LCP Desktop (build 129). Needs Node and network access once.
# Pinned: mathjax-full 3.2.2 (Apache-2.0), esbuild 0.24.2. The output is checked in.
set -euo pipefail
here=${0:A:h}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$here/package.json" "$here/entry.js" "$work/"
cd "$work"
npm install --no-audit --no-fund --save-exact
npx esbuild entry.js --bundle --format=iife --minify --target=es2020 --outfile=mathjax-lcp.js
cp mathjax-lcp.js "$here/../../Sources/LCPDesktop/Resources/MathJax/mathjax-lcp.js"
cp node_modules/mathjax-full/LICENSE "$here/../../Sources/LCPDesktop/Resources/MathJax/MathJax-LICENSE.txt"
shasum -a 256 "$here/../../Sources/LCPDesktop/Resources/MathJax/mathjax-lcp.js"
