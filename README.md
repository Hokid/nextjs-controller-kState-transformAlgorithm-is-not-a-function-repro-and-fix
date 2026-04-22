# TransformStream kState regression — minimum Next.js reproduction

Self-contained proof that this error is a Node.js 22 web streams regression
(not a Next.js bug, not an Alpine/musl bug):

```
TypeError: controller[kState].transformAlgorithm is not a function
  at transformStreamDefaultControllerPerformTransform (node:internal/webstreams/transformstream:527:37)
  at ? (node:internal/webstreams/transformstream:568:16)
  at process.processTicksAndRejections (node:internal/process/task_queues:103:5)
```

Related upstream discussion: [vercel/next.js discussion #75995](https://github.com/vercel/next.js/discussions/75995).

The `nextjs-app/` subfolder is a minimum Next.js 15 App Router app created
just for the repro.

## Run

From anywhere, point at this folder:

```bash
./run.sh                     # both envs on the broken stack (Node 22.22.2)
./run.sh local | docker | both

./run.sh --with-fix          # rerun against the candidate fix (Node 24.15.0)
./run.sh --with-fix docker   # flags and modes can combine
```

Exit code `0` means the error was reproduced in at least one env, `1` otherwise.
Ideal outcomes:

- Baseline run: both rows report ~94% hit rate → bug reproduces.
- `--with-fix` run: both rows report `0 / N` → fix verified.

Example baseline output:

```
Mode: baseline (known-broken stack)
Environment                      Node         libc / image       Hits / Attempts
-------------------------------- ------------ ------------------ -----------------
Host (nvm)                       v22.22.2     glibc              2260 / 2400
Docker                           v22.22.2     node:jod-alpine    2261 / 2400
```

Full stack traces are left in `./local.log` and `./docker.log`.

### `--with-fix` defaults and overrides

`--with-fix` swaps to:

- `NODE_VERSION` → `24.15.0` (current Active LTS)
- `NODE_IMAGE`   → `node:24-alpine` (docker base image)

Override either via env vars if you want to try a different candidate:

```bash
NODE_VERSION_FIX=20.20.0 NODE_IMAGE_FIX=node:20-alpine ./run.sh --with-fix
```

Same vars without `_FIX` override the baseline stack.

## Layout

```
.
├── README.md              ← this file
├── run.sh                 ← entry point (nvm, build, run, abort, grep, table)
├── abort-client.mjs       ← mid-body RST abort generator (uses only node:http)
├── Dockerfile             ← node:jod-alpine image; build context is nextjs-app/
└── nextjs-app/            ← self-contained Next.js 15 App Router app
    ├── package.json       ← next@15.4.11, react@19.1.5, react-dom@19.1.5
    ├── next.config.js     ← output: 'standalone'
    └── app/
        ├── layout.jsx
        ├── page.jsx
        └── example/
            └── [id]/
                └── page.jsx   ← dynamic streaming route with a Suspense boundary
```

## How the reproduction works

### The minimum Next.js app (`nextjs-app/app/example/[id]/page.jsx`)

1. Renders a large chunk of HTML synchronously (the "fast" half).
2. Opens a Suspense boundary whose child `<SlowSlot/>` awaits a 50 ms timer.
3. When the timer resolves, Next.js streams the resolved HTML as additional
   chunks through the same `TransformStream` that's piping the RSC payload
   to the client.

This is the minimal shape that exercises Next.js's outgoing RSC streaming
path. The route is explicitly `export const dynamic = 'force-dynamic'` so
Next.js doesn't prerender it to a static file at build time.

### The abort client (`abort-client.mjs`)

Each call:

1. opens a **fresh TCP socket** (`agent: false`, `Connection: close`) — Node's
   default keep-alive agent serializes many requests on one socket, which
   makes the abort window collapse; we need one socket per attempt;
2. awaits response headers via `http.request`'s response event;
3. reads **256–1280 bytes** of the body — comfortably mid-RSC-body;
4. calls `req.destroy()`, which RSTs the socket.

### Why the error fires

When the client RSTs, Next.js's outgoing `TransformStream`'s writable side
moves to `errored`. But the TransformStream has already scheduled chunks
for transform via `process.nextTick`. When those ticks run, the controller's
`[kState].transformAlgorithm` has been cleared (because the controller is
errored), and the internal code throws the observed `TypeError`.

Next.js catches the throw — note the `digest: '<hash>'` on each log line —
so it's noise, not a crash. Impact is Sentry/log spam, not a user-visible
outage.

### Why three rounds of 800

The bug is a race between "chunk queued for transform" and "tick runs." In
this minimum app the Suspense boundary is tuned so nearly every mid-body
abort lands in that window — on Node 22.22.2 the hit rate is ~94% (≈2260
per 2400 attempts). 2400 is enough headroom to see a clean signal and to
make a fix obvious: a single digit of residual hits means still broken,
zero means fixed.
