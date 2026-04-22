// Minimum Next.js config needed for the repro:
//   - output: 'standalone' so we can run with `node .next/standalone/server.js`,
//     matching a production deploy (where the bug was first seen).

const path = require('node:path')

/** @type {import('next').NextConfig} */
module.exports = {
  output: 'standalone',
  // Pin file-tracing to this app's dir so Next.js doesn't walk up and
  // accidentally pick up an outer repo's package-lock.json if this folder
  // happens to sit inside another project.
  outputFileTracingRoot: path.resolve(__dirname)
}
