// Minimum dynamic route that reliably exercises Next.js's outgoing RSC
// TransformStream pipeline:
//   - the top-level tree emits a chunk of HTML immediately
//   - a Suspense boundary holds the rest while <SlowSlot/> awaits a timer
//   - when the timer resolves, Next.js streams the resolved HTML as
//     additional chunks through the same TransformStream
//
// The bug fires when a client RSTs the connection *between* two streamed
// chunks — there are ticks queued on the server to transform the next
// chunk, but by the time they run the controller has moved to `errored`
// because the writable side noticed the disconnect, so `transformAlgorithm`
// is gone and the tick throws:
//
//   TypeError: controller[kState].transformAlgorithm is not a function

import { Suspense } from 'react'

async function SlowSlot({ id }) {
  // Spread the response out over time so mid-body aborts land in the gap.
  // 50ms is comfortably longer than the TCP RTT on loopback, which means
  // the abort-client reliably cuts the connection while the server still
  // has chunks queued for transform.
  await new Promise((resolve) => setTimeout(resolve, 50))

  return (
    <section>
      <h2>Slow slot for {id}</h2>
      {/* A large-ish payload so the second streamed chunk is definitely split
          across multiple transform calls. */}
      <p>{'lorem ipsum '.repeat(5000)}</p>
    </section>
  )
}

// Force the route to be dynamic — otherwise Next.js may prerender it at
// build time into a static file, bypassing the streaming path entirely.
export const dynamic = 'force-dynamic'

export default async function Page({ params }) {
  const { id } = await params

  return (
    <main>
      <h1>Example: {id}</h1>

      {/* Fast, immediate chunk: big enough that the abort-client, which reads
          256–1280 bytes before RST, always cuts mid-body. */}
      <p>{'fast content '.repeat(2000)}</p>

      <Suspense fallback={<p>Loading…</p>}>
        <SlowSlot id={id} />
      </Suspense>
    </main>
  )
}
